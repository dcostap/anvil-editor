assert(host_machine.system() == 'linux', 'The headless target requires Linux')
assert(lua_dep.version().version_compare('>=5.4'), 'The headless target uses Lua 5.4')
cmake = import('cmake')
options = cmake.subproject_options()
options.add_cmake_defines({
    'SDL_SHARED': 'OFF', 'SDL_STATIC': 'ON', 'SDL_UNIX_CONSOLE_BUILD': 'ON',
    'SDL_TEST_LIBRARY': 'OFF', 'SDL_TESTS': 'OFF', 'SDL_EXAMPLES': 'OFF',
    'SDL_VIDEO': 'OFF', 'SDL_AUDIO': 'OFF', 'SDL_RENDER': 'OFF', 'SDL_GPU': 'OFF',
    'SDL_CAMERA': 'OFF', 'SDL_DIALOG': 'OFF', 'SDL_JOYSTICK': 'OFF', 'SDL_HAPTIC': 'OFF',
    'SDL_HIDAPI': 'OFF', 'SDL_SENSOR': 'OFF', 'SDL_POWER': 'OFF', 'SDL_DBUS': 'OFF',
})
sdl = cmake.subproject('sdl3', options: options).dependency('SDL3-static')
# Meson 1.3 does not read SDL's version from its CMake project.
parts = []
foreach part : ['MAJOR', 'MINOR', 'MICRO']
    parts += cc.get_define('SDL_' + part + '_VERSION', prefix: '#include <SDL3/SDL_version.h>',
        args: ['-I' + anvil_source_root / 'subprojects/sdl3/include']).strip()
endforeach
meson.override_dependency('sdl3', declare_dependency(dependencies: sdl, version: '.'.join(parts)))
static_options = default_fallback_options + ['default_library=static']
tls = subproject('mbedtls', default_options: static_options)
net = subproject('sdl3_net', default_options: static_options)
deps = [lua_dep, libm, pcre2_dep, dependency('uchardet'), sdl, net.get_variable('sdl3_net_dep'),
        tls.get_variable('mbedtls_dep'), tls.get_variable('mbedx509_dep'), tls.get_variable('tfpsacrypto_dep'),
        subproject('qrcodegen').get_variable('qr_dep')]
anvil = executable('anvil',
    'main.c', '../api/api.c', '../api/system.c', '../api/utf8.c', '../api/encoding.c', '../shutdown_diagnostics.c',
    '../api/process.c', '../api/thread.c', '../api/channel.c', '../api/memory_stats.c', '../memory_stats.c',
    '../api/dirmonitor.c', '../api/dirmonitor/inotify.c', '../custom_events.c', '../arena_allocator.c',
    '../api/fuzzy.c', '../fuzzy.c', '../api/regex.c',
    '../api/net.c', '../api/machine.c', '../machine_frame.c', '../machine_tls.c', '../tcp_listeners.c',
    include_directories: '..', dependencies: deps,
    c_args: anvil_cargs + ['-DANVIL_HEADLESS', '-DANVIL_NET', '-DDIRMONITOR_INOTIFY', '-DANVIL_SDL_PROCESS_JOB'],
    install: true)
install_subdir('../../data/core', install_dir: 'share/anvil')
install_subdir('../../data/tools/agent-sessions', install_dir: 'share/anvil/tools')
run_command('ln', '-sfn', anvil_source_root / 'data', meson.current_build_dir() / 'data', check: true)
test('linux-machine', find_program('python3'), args: [files('../../tests/linux_machine.py'), anvil], timeout: 90)
