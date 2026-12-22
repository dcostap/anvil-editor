#include <SDL3_net/SDL_net.h>
#include <stdbool.h>
#include <stdlib.h>

#include <lua.h>
#include <lauxlib.h>
#include <lualib.h>

#include <psa/crypto.h>

#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>
#include <mbedtls/error.h>
#include <mbedtls/platform_util.h>

#include "../machine_tls.h"
#include "../tcp_listeners.h"
#ifdef _WIN32
#include <windows.h>
#include <sddl.h>
#else
#include <sys/stat.h>
#include <errno.h>
#endif

#define API_TYPE_NET_ADDRESS "NetAddress"
#define API_TYPE_NET_TCP "NetTCP"
#define API_TYPE_NET_UDP "NetUDP"
#define API_TYPE_NET_SERVER "NetServer"
#define API_TYPE_NET_DATAGRAM "NetDataGram"
#define API_TYPE_NET_TLS "NetTLS"

/* A positive code, so it differs from every mbedtls error. */
#define TLS_PIN_MISMATCH 1

typedef enum ConnectionType {
  TCP,
  UDP
} ConnectionType;

typedef struct Connection {
  void* socket;
  ConnectionType type;
  Uint16 port;
  bool is_ssl;
  /* False when a Machine TLS identity owns `conf`. */
  bool owns_conf;
  bool handshake_done;
  /* A client with a pin accepts only the certificate with that fingerprint, or any with an empty pin. */
  bool has_pin;
  char pin[ANVIL_MACHINE_TLS_FINGERPRINT];
  /* Keeps the server's TLS identity alive while the connection uses it. */
  int identity_ref;
  /* Bytes that the server read before it started TLS. The handshake reads them first. */
  unsigned char *prefix;
  size_t prefix_length, prefix_used;
  mbedtls_ssl_context ssl;
  mbedtls_ssl_config conf;
  mbedtls_x509_crt cacert;
} Connection;

typedef struct Address {
  NET_Address* address;
  char hostname[254];
} Address;

typedef struct Server {
  NET_Server* server;
  Uint16 port;
} Server;

typedef struct DataGram {
  NET_Datagram* datagram;
} DataGram;

static char CACERT_BUNDLE[1024] = { 0 };


static int sdl_mbedtls_send(void *ctx, const unsigned char *buf, size_t len) {
  Connection *self = ctx;

  if (NET_WriteToStreamSocket(self->socket, buf, (int)len)) {
    return (int)len;
  }

  return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

static int sdl_mbedtls_recv(void *ctx, unsigned char *buf, size_t len) {
  Connection *self = ctx;
  if (self->prefix) {
    size_t count = self->prefix_length - self->prefix_used;
    if (count > len) count = len;
    memcpy(buf, self->prefix + self->prefix_used, count);
    self->prefix_used += count;
    if (self->prefix_used == self->prefix_length) {
      SDL_free(self->prefix);
      self->prefix = NULL;
    }
    return (int)count;
  }
  int rc = NET_ReadFromStreamSocket(self->socket, buf, (int)len);

  if (rc > 0) return rc;
  if (rc == 0) return MBEDTLS_ERR_SSL_WANT_READ;

  return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

static bool is_ssl_retryable_read(int rc) {
  return
    rc == MBEDTLS_ERR_SSL_WANT_READ ||
    rc == MBEDTLS_ERR_SSL_WANT_WRITE ||
    rc == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET;
}

/* Runs the handshake, then checks a client's pin once. Returns 0, an mbedtls error or TLS_PIN_MISMATCH. */
static int tls_handshake(Connection *self) {
  if (self->handshake_done) return 0;
  int rc = mbedtls_ssl_handshake(&self->ssl);
  if (rc != 0) return rc;
  if (self->has_pin && self->pin[0]) {
    const mbedtls_x509_crt *peer = mbedtls_ssl_get_peer_cert(&self->ssl);
    char found[ANVIL_MACHINE_TLS_FINGERPRINT];
    if (!peer || !anvil_machine_tls_fingerprint(peer->raw.p, peer->raw.len, found) || strcmp(found, self->pin) != 0)
      return TLS_PIN_MISMATCH;
  }
  self->handshake_done = true;
  return 0;
}

static void push_tls_error(lua_State *L, int rc) {
  if (rc == TLS_PIN_MISMATCH) {
    lua_pushstring(L, "The Machine's certificate changed. Pair with the Machine again");
    return;
  }
  char errbuf[128];
  mbedtls_strerror(rc, errbuf, sizeof(errbuf));
  lua_pushstring(L, errbuf);
}

/* Frees the TLS state and the socket. Safe to call more than once. */
static void close_connection(lua_State *L, Connection *self) {
  if (self->socket) {
    if (self->is_ssl) {
      mbedtls_ssl_close_notify(&self->ssl);
      mbedtls_ssl_free(&self->ssl);
      if (self->owns_conf) mbedtls_ssl_config_free(&self->conf);
      mbedtls_x509_crt_free(&self->cacert);
      self->is_ssl = false;
    }
    NET_DestroyStreamSocket(self->socket);
    self->socket = NULL;
  }
  SDL_free(self->prefix);
  self->prefix = NULL;
  if (self->identity_ref != LUA_NOREF) {
    luaL_unref(L, LUA_REGISTRYINDEX, self->identity_ref);
    self->identity_ref = LUA_NOREF;
  }
}

bool load_cacert_bundle(mbedtls_x509_crt *cacert) {
  // load previous or path to custom bundle like https://curl.se/ca/cacert.pem
  if (
    strlen(CACERT_BUNDLE) > 0
    &&
    mbedtls_x509_crt_parse_file(cacert, CACERT_BUNDLE) == 0
  )
    return true;

#if defined(SDL_PLATFORM_LINUX) || defined(SDL_PLATFORM_UNIX) || \
    defined(SDL_PLATFORM_FREEBSD) || defined(SDL_PLATFORM_NETBSD) || \
    defined(SDL_PLATFORM_OPENBSD)
  const char *paths[] = {
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/usr/local/share/certs/ca-root-nss.crt",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    "/etc/ssl/cert.pem",
    NULL
  };

  for (int i = 0; paths[i]; i++) {
    if (mbedtls_x509_crt_parse_file(cacert, paths[i]) == 0) {
      strcpy(CACERT_BUNDLE, paths[i]);
      return true;
    }
  }
#endif

  return false;
}

/******************************************************************************/
/* Library Functions                                                          */
/******************************************************************************/

static int f_set_cacert_path(lua_State* L) {
  size_t length;
  const char* path = luaL_checklstring(L, 1, &length);
  luaL_argcheck(L, length < sizeof(CACERT_BUNDLE), 1, "path is too long");
  memcpy(CACERT_BUNDLE, path, length + 1);
  return 0;
}

static int f_get_cacert_path(lua_State* L) {
  if (strlen(CACERT_BUNDLE) > 0) {
    lua_pushstring(L, CACERT_BUNDLE);
  } else {
    mbedtls_x509_crt cacert;
    mbedtls_x509_crt_init(&cacert);

    if (load_cacert_bundle(&cacert))
      lua_pushstring(L, CACERT_BUNDLE);
    else
      lua_pushnil(L);

    mbedtls_x509_crt_free(&cacert);
  }

  return 1;
}

static int f_resolve_address(lua_State* L) {
  size_t length;
  const char* hostname = luaL_checklstring(L, 1, &length);

  // URLs and HTTP redirects supply this name. A valid DNS name always fits.
  if (length >= sizeof(((Address*)0)->hostname)) {
    lua_pushnil(L);
    lua_pushliteral(L, "host name is too long");
    return 2;
  }

  NET_Address* address;
  if ((address = NET_ResolveHostname(hostname)) != NULL) {
    Address* self = lua_newuserdata(L, sizeof(Address));
    self->address = address;
    memcpy(self->hostname, hostname, length + 1);
    luaL_setmetatable(L, API_TYPE_NET_ADDRESS);
    return 1;
  }

  lua_pushnil(L);
  lua_pushstring(L, SDL_GetError());
  return 2;
}

static int f_get_local_addresses(lua_State* L) {
  int count = 0;
  NET_Address** list = NET_GetLocalAddresses(&count);

  if (!list) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
  } else if (count > 0) {
    lua_createtable(L, count, 0);
    for(int i=0; i<count; i++) {
      Address* self = lua_newuserdata(L, sizeof(Address));
      NET_RefAddress(list[i]);
      self->address = list[i];
      SDL_strlcpy(self->hostname, NET_GetAddressString(list[i]), sizeof(self->hostname));
      luaL_setmetatable(L, API_TYPE_NET_ADDRESS);
      lua_rawseti(L, -2, i+1);
    }
  } else {
    lua_pushnil(L);
    lua_pushstring(L, "no local address found");
  }

  NET_FreeLocalAddresses(list);

  return count > 0 ? 1 : 2;
}

/* `net.open_tcp(address, port, ssl, pin)`. With `pin`, TLS skips the certificate authorities and accepts only
   the certificate with that SHA-256 fingerprint, or any certificate when `pin` is empty. */
static int f_open_tcp(lua_State* L) {
  Address* address = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  unsigned short port = luaL_checkinteger(L, 2);
  bool ssl = lua_isnoneornil(L, 3) ? false : lua_toboolean(L, 3);
  size_t pin_length = 0;
  const char *pin = luaL_optlstring(L, 4, NULL, &pin_length);
  if (pin && pin_length != 0 && pin_length != ANVIL_MACHINE_TLS_FINGERPRINT - 1)
    return luaL_argerror(L, 4, "a fingerprint has 64 hex digits");

  NET_StreamSocket* socket = NET_CreateClient(address->address, port, 0);

  if (socket == NULL) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  Connection* self = lua_newuserdata(L, sizeof(Connection));
  memset(self, 0, sizeof(*self));
  self->type = TCP;
  self->socket = socket;
  self->port = port;
  self->identity_ref = LUA_NOREF;

  luaL_setmetatable(L, API_TYPE_NET_TCP);

  if (!ssl) return 1;

  self->is_ssl = true;
  self->owns_conf = true;
  mbedtls_ssl_init(&self->ssl);
  mbedtls_ssl_config_init(&self->conf);
  mbedtls_x509_crt_init(&self->cacert);

  int rc = MBEDTLS_ERR_SSL_INTERNAL_ERROR;
  if (psa_crypto_init() != PSA_SUCCESS)
    goto ssl_error;

  if (
    (rc = mbedtls_ssl_config_defaults(
      &self->conf,
      MBEDTLS_SSL_IS_CLIENT,
      MBEDTLS_SSL_TRANSPORT_STREAM,
      MBEDTLS_SSL_PRESET_DEFAULT
    )) != 0
  )
    goto ssl_error;

  if (pin) {
    self->has_pin = true;
    memcpy(self->pin, pin, pin_length);
    self->pin[pin_length] = 0;
    mbedtls_ssl_conf_authmode(&self->conf, MBEDTLS_SSL_VERIFY_NONE);
  } else if (load_cacert_bundle(&self->cacert)) {
    mbedtls_ssl_conf_ca_chain(&self->conf, &self->cacert, NULL);
    mbedtls_ssl_conf_authmode(&self->conf, MBEDTLS_SSL_VERIFY_REQUIRED);
  } else {
    mbedtls_ssl_conf_authmode(&self->conf, MBEDTLS_SSL_VERIFY_NONE);
  }

  if ((rc = mbedtls_ssl_setup(&self->ssl, &self->conf)) != 0)
    goto ssl_error;

  if((rc = mbedtls_ssl_set_hostname(&self->ssl, address->hostname)) != 0)
    goto ssl_error;

  mbedtls_ssl_set_bio(
    &self->ssl, self, sdl_mbedtls_send, sdl_mbedtls_recv, NULL
  );

  return 1;

ssl_error:
  close_connection(L, self);
  lua_pushnil(L);
  push_tls_error(L, rc);

  return 2;
}

static int f_open_udp(lua_State* L) {
  Address* address = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  unsigned short port = luaL_checkinteger(L, 2);

  NET_DatagramSocket* socket = NET_CreateDatagramSocket(address->address, port, 0);

  if (socket == NULL) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  Connection* self = lua_newuserdata(L, sizeof(Connection));
  self->type = UDP;
  self->socket = socket;
  self->port = port;

  luaL_setmetatable(L, API_TYPE_NET_UDP);

  return 1;
}

static int f_create_server(lua_State* L) {
  int params = lua_gettop(L);

  Address* address = NULL;
  unsigned short port = 0;

  if (params > 1) {
    address = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
    port = luaL_checkinteger(L, 2);
  } else {
    port = luaL_checkinteger(L, 1);
  }

  SDL_PropertiesID props = 0;
#ifdef _WIN32
  /* On Windows, SO_REUSEADDR lets a second server bind a port that a server
     already listens on. Both then get some of the clients. */
  props = SDL_CreateProperties();
  if (props) SDL_SetBooleanProperty(props, NET_PROP_SERVER_REUSEADDR_BOOLEAN, false);
#endif
  NET_Server* server = NET_CreateServer(
    address ? address->address : NULL, port, props
  );
  if (props) SDL_DestroyProperties(props);

  if (server == NULL) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  Server* self = lua_newuserdata(L, sizeof(Server));
  self->server = server;
  self->port = port;

  luaL_setmetatable(L, API_TYPE_NET_SERVER);

  return 1;
}

/* `net.port_listening(port)`: true when a listener of this PC holds the TCP port on any address, false when
   none does, and nil when this PC cannot tell. See tcp_listeners.h. */
static int f_port_listening(lua_State *L) {
  lua_Integer port = luaL_checkinteger(L, 1);
  luaL_argcheck(L, port >= 1 && port <= 65535, 1, "a port is 1 to 65535");
  int listening = anvil_tcp_port_listening((unsigned short)port);
  if (listening < 0) lua_pushnil(L); else lua_pushboolean(L, listening);
  return 1;
}

/* Local control credentials must not use Lua's predictable random generator. */
static int f_random_token(lua_State *L) {
  unsigned char bytes[32];
  char text[65];
  if (psa_crypto_init() != PSA_SUCCESS || psa_generate_random(bytes, sizeof(bytes)) != PSA_SUCCESS)
    return luaL_error(L, "Cannot generate a local control credential");
  static const char hex[] = "0123456789abcdef";
  for (size_t i = 0; i < sizeof(bytes); i++) {
    text[i * 2] = hex[bytes[i] >> 4];
    text[i * 2 + 1] = hex[bytes[i] & 15];
  }
  text[64] = 0;
  lua_pushlstring(L, text, 64);
  return 1;
}

/* Credential discovery is private even when the portable app's parent folder is shared. */
static int f_private_directory(lua_State *L) {
  const char *path = luaL_checkstring(L, 1);
  bool ok = false;
#ifdef _WIN32
  wchar_t *wide = (wchar_t *)SDL_iconv_string("WCHAR_T", "UTF-8", path, strlen(path) + 1);
  HANDLE token = NULL;
  TOKEN_USER *user = NULL;
  wchar_t *sid = NULL;
  PSECURITY_DESCRIPTOR descriptor = NULL;
  DWORD size = 0;
  if (!wide) goto done;
  if (!CreateDirectoryW(wide, NULL) && GetLastError() != ERROR_ALREADY_EXISTS) goto done;
  DWORD attrs = GetFileAttributesW(wide);
  if (attrs == INVALID_FILE_ATTRIBUTES || !(attrs & FILE_ATTRIBUTE_DIRECTORY) || (attrs & FILE_ATTRIBUTE_REPARSE_POINT)) goto done;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) goto done;
  GetTokenInformation(token, TokenUser, NULL, 0, &size);
  user = SDL_malloc(size);
  if (!user || !GetTokenInformation(token, TokenUser, user, size, &size) ||
      !ConvertSidToStringSidW(user->User.Sid, &sid)) goto done;
  wchar_t sddl[256];
  if (_snwprintf(sddl, 256, L"D:P(A;OICI;FA;;;%ls)", sid) < 0) goto done;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, SDDL_REVISION_1, &descriptor, NULL)) goto done;
  ok = SetFileSecurityW(wide, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, descriptor) != FALSE;
done:
  if (descriptor) LocalFree(descriptor);
  if (sid) LocalFree(sid);
  if (token) CloseHandle(token);
  SDL_free(user);
  SDL_free(wide);
#else
  struct stat info;
  if (mkdir(path, 0700) == 0 || errno == EEXIST)
    ok = lstat(path, &info) == 0 && S_ISDIR(info.st_mode) && chmod(path, 0700) == 0;
#endif
  if (!ok) return luaL_error(L, "Cannot create a private credential directory");
  lua_pushboolean(L, true);
  return 1;
}

/* Makes a new Machine TLS identity. Returns its key and certificate in DER. */
static int f_create_tls_identity(lua_State *L) {
  unsigned char *key, *cert;
  size_t key_length, cert_length;
  int rc = anvil_machine_tls_create(&key, &key_length, &cert, &cert_length);
  if (rc != 0) {
    lua_pushnil(L);
    push_tls_error(L, rc);
    return 2;
  }
  lua_pushlstring(L, (const char *)key, key_length);
  lua_pushlstring(L, (const char *)cert, cert_length);
  mbedtls_platform_zeroize(key, key_length);
  free(key);
  free(cert);
  return 2;
}

/* `net.tls_identity(key, cert)` loads a Machine server's TLS identity for `connection:start_tls`. */
static int f_tls_identity(lua_State *L) {
  size_t key_length, cert_length;
  const char *key = luaL_checklstring(L, 1, &key_length);
  const char *cert = luaL_checklstring(L, 2, &cert_length);
  AnvilMachineTls *self = lua_newuserdata(L, sizeof(AnvilMachineTls));
  int rc = anvil_machine_tls_init(self, (const unsigned char *)key, key_length, (const unsigned char *)cert, cert_length);
  if (rc != 0) {
    anvil_machine_tls_free(self);
    lua_pushnil(L);
    push_tls_error(L, rc);
    return 2;
  }
  luaL_setmetatable(L, API_TYPE_NET_TLS);
  return 1;
}

static int m_tls_fingerprint(lua_State *L) {
  AnvilMachineTls *self = luaL_checkudata(L, 1, API_TYPE_NET_TLS);
  lua_pushstring(L, self->fingerprint);
  return 1;
}

static int mm_tls_gc(lua_State *L) {
  AnvilMachineTls *self = luaL_checkudata(L, 1, API_TYPE_NET_TLS);
  anvil_machine_tls_free(self);
  return 0;
}

static int f_gc(lua_State *L) {
  NET_Quit();
  return 0;
}

/******************************************************************************/
/* Address Methods                                                            */
/******************************************************************************/

static int m_address_wait_until_resolved(lua_State* L) {
  Address* self = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  Sint32 timeout = (Sint32)luaL_optinteger(L, 2, 0);
  NET_Status status = NET_WaitUntilResolved(self->address, timeout);

  int ret = 1;
  switch(status){
    case NET_SUCCESS:
      lua_pushstring(L, "success");
      break;
    case NET_WAITING:
      lua_pushstring(L, "waiting");
      break;
    case NET_FAILURE:
      lua_pushstring(L, "failure");
      lua_pushstring(L, SDL_GetError());
      ret++;
      break;
  }

  return ret;
}

static int m_address_get_status(lua_State* L) {
  Address* self = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  NET_Status status = NET_GetAddressStatus(self->address);

  int ret = 1;
  switch(status){
    case NET_SUCCESS:
      lua_pushstring(L, "success");
      break;
    case NET_WAITING:
      lua_pushstring(L, "waiting");
      break;
    case NET_FAILURE:
      lua_pushstring(L, "failure");
      lua_pushstring(L, SDL_GetError());
      ret++;
      break;
  }

  return ret;
}

static int m_address_get_ip(lua_State* L) {
  Address* self = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  const char* address = NET_GetAddressString(self->address);

  if (address)
    lua_pushstring(L, address);
  else
    lua_pushnil(L);

  return 1;
}

static int m_address_get_hostname(lua_State* L) {
  Address* self = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  if(strlen(self->hostname) > 0) {
    lua_pushstring(L, self->hostname);
    return 1;
  }
  return m_address_get_ip(L);
}

static int mm_address_tostring(lua_State* L) {
  return m_address_get_hostname(L);
}

static int mm_address_gc(lua_State* L) {
  Address* self = (Address*) luaL_checkudata(L, 1, API_TYPE_NET_ADDRESS);
  NET_UnrefAddress(self->address);
  return 0;
}

/******************************************************************************/
/* Server                                                                     */
/******************************************************************************/

static int m_server_accept(lua_State* L) {
  Server* self = (Server*) luaL_checkudata(L, 1, API_TYPE_NET_SERVER);
  if (!self->server) return luaL_error(L, "Server is closed");

  NET_StreamSocket *client_socket = NULL;
  bool accepted = NET_AcceptClient(self->server, &client_socket);

  if (!accepted) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  } else if(client_socket) {
    Connection* client = lua_newuserdata(L, sizeof(Connection));
    memset(client, 0, sizeof(*client));
    client->type = TCP;
    client->socket = client_socket;
    client->identity_ref = LUA_NOREF;
    luaL_setmetatable(L, API_TYPE_NET_TCP);
  } else {
    lua_pushnil(L);
  }

  return 1;
}

static int m_server_get_port(lua_State* L) {
  Server* self = (Server*) luaL_checkudata(L, 1, API_TYPE_NET_SERVER);
  lua_pushinteger(L, self->port);
  return 1;
}

static int mm_server_gc(lua_State* L) {
  Server* self = (Server*) luaL_checkudata(L, 1, API_TYPE_NET_SERVER);
  NET_DestroyServer(self->server);
  self->server = NULL;
  return 0;
}

/******************************************************************************/
/* TCP Methods                                                                */
/******************************************************************************/

static int m_tcp_wait_until_connected(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  Sint32 timeout = (Sint32)luaL_optinteger(L, 2, 0);

  double start_time = (
    SDL_GetPerformanceCounter() / (double) SDL_GetPerformanceFrequency()
  ) * 1000;

  // First check the TCP connection status
  NET_Status status = NET_WaitUntilConnected(self->socket, timeout);

  int ret = 1;

  if (status != NET_SUCCESS) {
    switch (status){
      case NET_WAITING:
        lua_pushstring(L, "waiting");
        break;
      case NET_FAILURE:
        lua_pushstring(L, "failure");
        lua_pushstring(L, SDL_GetError());
        ret++;
        break;
      case NET_SUCCESS:
        // never reached, used to silence warning
        break;
    }
    return ret;
  }

  // Now check handshake status if ssl enabled
  hand_shake:
  if (self->is_ssl) {
    int rc = tls_handshake(self);
    if (rc == 0) {
      lua_pushstring(L, "success");
    } else if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) {
      double end_time =
        (SDL_GetPerformanceCounter() / (double) SDL_GetPerformanceFrequency())
        * 1000
        - start_time
      ;
      if(timeout == -1 || (timeout > 0 && timeout > end_time)) {
        SDL_Delay(5);
        goto hand_shake;
      }
      lua_pushstring(L, "waiting");
    } else {
      lua_pushstring(L, "failure");
      push_tls_error(L, rc);
      ret++;
    }
    return ret;
  }

  lua_pushstring(L, "success");
  return ret;
}


static int m_tcp_get_address(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);

  NET_Address* address = NET_GetStreamSocketAddress(self->socket);

  if(!address) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  Address* addr = (Address*) lua_newuserdata(L, sizeof(Address));
  addr->address = address;
  addr->hostname[0] = '\0';
  luaL_setmetatable(L, API_TYPE_NET_ADDRESS);

  return 1;
}

static int m_tcp_get_status(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);

  NET_Status status = NET_GetConnectionStatus(self->socket);

  int ret = 1;

  // If TCP is not ready, just return TCP status
  if (status != NET_SUCCESS) {
    switch (status){
      case NET_WAITING:
        lua_pushstring(L, "waiting");
        break;
      case NET_FAILURE:
        lua_pushstring(L, "failure");
        lua_pushstring(L, SDL_GetError());
        ret++;
        break;
      case NET_SUCCESS:
        // never reached, used to silence warning
        break;
    }
    return ret;
  }

  // If TCP succeeded and it's SSL, do handshake
  if (self->is_ssl) {
    int rc = tls_handshake(self);

    if (rc == 0) {
      lua_pushstring(L, "success");
    } else if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) {
      lua_pushstring(L, "waiting");
    } else {
      lua_pushstring(L, "failure");
      push_tls_error(L, rc);
      ret++;
    }
    return ret;
  }

  lua_pushstring(L, "success");
  return ret;
}

static int m_tcp_write(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);

  size_t data_len = 0;
  const char* data = luaL_checklstring(L, 2, &data_len);

  if (!self->is_ssl) {
    bool sent = NET_WriteToStreamSocket(self->socket, data, data_len);

    if (!sent) {
      lua_pushboolean(L, 0);
      lua_pushstring(L, SDL_GetError());
      return 2;
    }

    lua_pushboolean(L, 1);
  } else {
    // A pinned client sends nothing before the Machine's certificate matches.
    int rc = self->has_pin ? tls_handshake(self) : 0;
    // Each call writes at most one record. The socket queues every byte, so the loop does not wait.
    for (size_t sent = 0; rc == 0 && sent < data_len; ) {
      rc = mbedtls_ssl_write(&self->ssl, (const unsigned char*)data + sent, data_len - sent);
      if (rc > 0) {
        sent += (size_t)rc;
        rc = 0;
      } else if (rc == 0) {
        rc = MBEDTLS_ERR_SSL_INTERNAL_ERROR;
      }
    }
    if (rc != 0) {
      lua_pushboolean(L, 0);
      push_tls_error(L, rc);
      return 2;
    }
    lua_pushboolean(L, 1);
  }

  return 1;
}

static int m_tcp_get_pending_writes(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);

  int pending = NET_GetStreamSocketPendingWrites(self->socket);

  if(pending == -1) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  lua_pushinteger(L, pending);

  return 1;
}

static int m_tcp_wait_until_drained(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  Sint32 timeout = (Sint32)luaL_optinteger(L, 2, 0);

  int pending = NET_WaitUntilStreamSocketDrained(self->socket, timeout);

  if(pending == -1) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  lua_pushinteger(L, pending);

  return 1;
}

static int m_tcp_read(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  const size_t max_len = luaL_checkinteger(L, 2);

  char* data = SDL_malloc(max_len);

  int return_count = 1;
  if (!self->is_ssl) {
    size_t received = NET_ReadFromStreamSocket(self->socket, data, max_len);
    if (received == -1) {
      lua_pushnil(L);
      lua_pushstring(L, SDL_GetError());
      return_count = 2;
    } else {
      lua_pushlstring(L, data, received);
    }
  } else {
    int rc = self->has_pin ? tls_handshake(self) : 0;
    if (rc == 0) rc = mbedtls_ssl_read(&self->ssl, (unsigned char*) data, max_len);
    if (rc >= 0) {
      lua_pushlstring(L, data, rc);
    } else if (is_ssl_retryable_read(rc)) {
      lua_pushstring(L, "");
    } else {
      lua_pushnil(L);
      push_tls_error(L, rc);
      return_count = 2;
    }
  }

  SDL_free(data);

  return return_count;
}

/* `connection:start_tls(identity, prefix)` makes an accepted connection a TLS server connection.
   `prefix` holds the bytes that the caller already read, such as the start of the handshake. */
static int m_tcp_start_tls(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  AnvilMachineTls* identity = luaL_checkudata(L, 2, API_TYPE_NET_TLS);
  size_t prefix_length = 0;
  const char* prefix = luaL_optlstring(L, 3, "", &prefix_length);
  if (!self->socket || self->is_ssl) return luaL_error(L, "The connection cannot start TLS");
  if (prefix_length > 0) {
    self->prefix = SDL_malloc(prefix_length);
    if (!self->prefix) return luaL_error(L, "Out of memory");
    memcpy(self->prefix, prefix, prefix_length);
    self->prefix_length = prefix_length;
    self->prefix_used = 0;
  }
  mbedtls_ssl_init(&self->ssl);
  int rc = mbedtls_ssl_setup(&self->ssl, &identity->conf);
  if (rc != 0) {
    mbedtls_ssl_free(&self->ssl);
    lua_pushboolean(L, 0);
    push_tls_error(L, rc);
    return 2;
  }
  mbedtls_x509_crt_init(&self->cacert);
  mbedtls_ssl_set_bio(&self->ssl, self, sdl_mbedtls_send, sdl_mbedtls_recv, NULL);
  self->is_ssl = true;
  self->owns_conf = false;
  lua_pushvalue(L, 2);
  self->identity_ref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushboolean(L, 1);
  return 1;
}

/* The lowercase hex SHA-256 of the peer's TLS certificate, or nil. */
static int m_tcp_get_peer_fingerprint(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  const mbedtls_x509_crt *peer = self->is_ssl && self->socket ? mbedtls_ssl_get_peer_cert(&self->ssl) : NULL;
  char fingerprint[ANVIL_MACHINE_TLS_FINGERPRINT];
  if (!peer || !anvil_machine_tls_fingerprint(peer->raw.p, peer->raw.len, fingerprint)) {
    lua_pushnil(L);
    return 1;
  }
  lua_pushstring(L, fingerprint);
  return 1;
}

static int m_tcp_close(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_TCP);
  close_connection(L, self);
  return 0;
}

static int mm_tcp_gc(lua_State* L) {
  return m_tcp_close(L);
}

/******************************************************************************/
/* UDP Methods                                                                */
/******************************************************************************/

static int m_udp_send(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_UDP);
  Address* address = (Address*) luaL_checkudata(L, 2, API_TYPE_NET_ADDRESS);
  Uint16 port = (Uint16)luaL_checkinteger(L, 3);

  size_t data_len = 0;
  const char* data = luaL_checklstring(L, 4, &data_len);

  bool sent = NET_SendDatagram(self->socket, address->address, port, data, data_len);

  if(!sent) {
    lua_pushboolean(L, 0);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  lua_pushboolean(L, 1);

  return 1;
}

static int m_udp_receive(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_UDP);

  NET_Datagram *dgram = NULL;

  bool received = NET_ReceiveDatagram(self->socket, &dgram);

  if(!received) {
    lua_pushnil(L);
    lua_pushstring(L, SDL_GetError());
    return 2;
  }

  if (dgram) {
    DataGram* data = (DataGram*) lua_newuserdata(L, sizeof(DataGram));
    data->datagram = dgram;
    luaL_setmetatable(L, API_TYPE_NET_DATAGRAM);
    return 1;
  }

  return 0;
}

static int m_udp_close(lua_State* L) {
  Connection* self = (Connection*) luaL_checkudata(L, 1, API_TYPE_NET_UDP);
  if (self->socket) {
    NET_DestroyDatagramSocket(self->socket);
    self->socket = NULL;
  }
  return 0;
}

static int mm_udp_gc(lua_State* L) {
  return m_udp_close(L);
}

/******************************************************************************/
/* DataGram                                                                   */
/******************************************************************************/

static int m_datagram_get_data(lua_State* L) {
  DataGram* self = (DataGram*) luaL_checkudata(L, 1, API_TYPE_NET_DATAGRAM);
  lua_pushlstring(L, (const char*)self->datagram->buf, self->datagram->buflen);
  return 1;
}

static int m_datagram_get_address(lua_State* L) {
  DataGram* self = (DataGram*) luaL_checkudata(L, 1, API_TYPE_NET_DATAGRAM);
  Address* address = (Address*) lua_newuserdata(L, sizeof(Address));
  address->address = self->datagram->addr;
  address->hostname[0] = '\0';
  NET_RefAddress(address->address);
  luaL_setmetatable(L, API_TYPE_NET_ADDRESS);
  return 1;
}

static int m_datagram_get_port(lua_State* L) {
  DataGram* self = (DataGram*) luaL_checkudata(L, 1, API_TYPE_NET_DATAGRAM);
  lua_pushinteger(L, self->datagram->port);
  return 1;
}

static int mm_datagram_gc(lua_State* L) {
  DataGram* self = (DataGram*) luaL_checkudata(L, 1, API_TYPE_NET_DATAGRAM);
  NET_DestroyDatagram(self->datagram);
  return 0;
}


static const struct luaL_Reg net_lib[] = {
  { "set_cacert_path",     f_set_cacert_path     },
  { "get_cacert_path",     f_get_cacert_path     },
  { "resolve_address",     f_resolve_address     },
  { "get_local_addresses", f_get_local_addresses },
  { "open_tcp",            f_open_tcp            },
  { "open_udp",            f_open_udp            },
  { "create_server",       f_create_server       },
  { "port_listening",      f_port_listening      },
  { "random_token",        f_random_token        },
  { "private_directory",   f_private_directory   },
  { "create_tls_identity", f_create_tls_identity },
  { "tls_identity",        f_tls_identity        },
  { "__gc",                f_gc                  },
  { NULL, NULL}
};

static const struct luaL_Reg net_address_object[] = {
  { "wait_until_resolved", m_address_wait_until_resolved },
  { "get_status",          m_address_get_status          },
  { "get_hostname",        m_address_get_hostname        },
  { "get_ip",              m_address_get_ip              },
  { "__tostring",          mm_address_tostring           },
  { "__gc",                mm_address_gc                 },
  { NULL, NULL}
};

static const struct luaL_Reg net_server_object[] = {
  { "accept",   m_server_accept   },
  { "get_port", m_server_get_port },
  { "close",    mm_server_gc      },
  { "__gc",     mm_server_gc      },
  { NULL, NULL}
};

static const struct luaL_Reg net_tcp_object[] = {
  { "read",                 m_tcp_read                 },
  { "write",                m_tcp_write                },
  { "get_status",           m_tcp_get_status           },
  { "get_address",          m_tcp_get_address          },
  { "get_pending_writes",   m_tcp_get_pending_writes   },
  { "wait_until_drained",   m_tcp_wait_until_drained   },
  { "wait_until_connected", m_tcp_wait_until_connected },
  { "start_tls",            m_tcp_start_tls            },
  { "get_peer_fingerprint", m_tcp_get_peer_fingerprint },
  { "close",                m_tcp_close                },
  { "__gc",                 mm_tcp_gc                  },
  { NULL, NULL}
};

static const struct luaL_Reg net_tls_object[] = {
  { "fingerprint", m_tls_fingerprint },
  { "__gc",        mm_tls_gc         },
  { NULL, NULL}
};

static const struct luaL_Reg net_udp_object[] = {
  { "send",             m_udp_send             },
  { "receive",          m_udp_receive          },
  { "close",            m_udp_close            },
  { "__gc",             mm_udp_gc              },
  { NULL, NULL}
};

static const struct luaL_Reg net_datagram_object[] = {
  { "get_data",    m_datagram_get_data    },
  { "get_address", m_datagram_get_address },
  { "get_port",    m_datagram_get_port    },
  { "__gc",        mm_datagram_gc         },
  { NULL, NULL}
};


#ifdef LUA_JITLIBNAME
static void luajit_register_net_gc(lua_State *L) {
  lua_newuserdata(L, 1);
  if (luaL_newmetatable(L, "luajit_net_gc_mt")) {
      lua_pushcfunction(L, f_gc);
      lua_setfield(L, -2, "__gc");
  }
  lua_setmetatable(L, -2);
  lua_setfield(L, LUA_REGISTRYINDEX, "luajit_net_gc");
}
#endif

int luaopen_net(lua_State *L) {
  if(!NET_Init()) {
    luaL_error(L, "Error initializing network subsystem: %s", SDL_GetError());
  }

  luaL_newmetatable(L, API_TYPE_NET_ADDRESS);
  luaL_setfuncs(L, net_address_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

  luaL_newmetatable(L, API_TYPE_NET_SERVER);
  luaL_setfuncs(L, net_server_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

  luaL_newmetatable(L, API_TYPE_NET_TCP);
  luaL_setfuncs(L, net_tcp_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

  luaL_newmetatable(L, API_TYPE_NET_TLS);
  luaL_setfuncs(L, net_tls_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

  luaL_newmetatable(L, API_TYPE_NET_UDP);
  luaL_setfuncs(L, net_udp_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

  luaL_newmetatable(L, API_TYPE_NET_DATAGRAM);
  luaL_setfuncs(L, net_datagram_object, 0);
  lua_pushvalue(L, -1);
  lua_setfield(L, -2, "__index");

#ifdef LUA_JITLIBNAME
  luajit_register_net_gc(L);
#endif

  luaL_newlib(L, net_lib);

  return 1;
}
