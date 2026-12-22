project('anvil',
    ['c', 'cpp'],
    version : '1.16.0',
    license : 'MIT',
    meson_version : '>= 0.63',
    default_options : [
        'c_std=gnu11',
        'cpp_std=c++11',
        'wrap_mode=nofallback'
    ]
)

version = meson.project_version()
# Plugins declare this API version in their mod-version header. It is separate from the app version.
mod_version = ['3', '10', '1']
anvil_source_root = meson.current_source_dir()
anvil_build_root = meson.current_build_dir()
cc = meson.get_compiler('c')

if not get_option('machine_only')
    subdir('scripts/sync-subprojects')
endif

#===============================================================================
# Enable static linking on windows
#===============================================================================
if host_machine.system() == 'windows'
    use_forcefallback = get_option('wrap_mode') == 'forcefallback'
    use_static_sys_libs = cc.get_id() == 'gcc' or cc.get_id() == 'clang'
    if use_forcefallback and use_static_sys_libs
        add_global_link_arguments(['-static'], language: ['c', 'cpp'])
    endif
endif

#===============================================================================
# Configure output directories
#===============================================================================
if get_option('portable') or host_machine.system() == 'windows'
    anvil_bindir = '/'
    anvil_docdir = '/doc'
    anvil_datadir = '/data'
elif get_option('bundle') and host_machine.system() == 'darwin'
    anvil_bindir = 'Contents/MacOS'
    anvil_docdir = 'Contents/Resources'
    anvil_datadir = 'Contents/Resources'
else
    anvil_bindir = 'bin'
    anvil_docdir = 'share/doc/anvil'
    anvil_datadir = 'share/anvil'
endif

#===============================================================================
# System dependency settings
#===============================================================================
use_system_lua = get_option('use_system_lua')

#===============================================================================
# If jit enabled search for luajit first to properly set project version
#===============================================================================
lua_jit_found = false
if get_option('jit') and not get_option('machine_only')
    if not use_system_lua
        luajit_subproject = subproject(
            'luajit',
            default_options: ['default_library=static', 'data_dir='+anvil_datadir]
        )
        luajit_dep = luajit_subproject.get_variable('luajit_dep')
        luajit_vmdef = luajit_subproject.get_variable('luajit_vmdef')
    else
        luajit_dep = dependency('luajit', required : false,
            default_options: ['default_library=static']
        )
    endif

    if luajit_dep.found()
        lua_jit_found = true
        version += '-jit'
    endif
endif

#===============================================================================
# Project version including git commit if possible
#===============================================================================
if get_option('buildtype') != 'release'
    git_command = find_program('git', required : false)

    if git_command.found()
        git_commit = run_command(
            [git_command, 'rev-parse', 'HEAD'],
            check : false
        ).stdout().strip()

        if git_commit != ''
            version += ' (git-' + git_commit.substring(0, 8) + ')'
        endif
    endif
endif

#===============================================================================
# Configuration
#===============================================================================
conf_data = configuration_data()
conf_data.set('PROJECT_BUILD_DIR', meson.current_build_dir())
conf_data.set('PROJECT_SOURCE_DIR', meson.current_source_dir())
conf_data.set('PROJECT_VERSION', version)
conf_data.set('PROJECT_ASSEMBLY_VERSION', meson.project_version() + '.0')
conf_data.set('MOD_VERSION_MAJOR', mod_version[0])
conf_data.set('MOD_VERSION_MINOR', mod_version[1])
conf_data.set('MOD_VERSION_PATCH', mod_version[2])

#===============================================================================
# Compiler Settings
#===============================================================================
if host_machine.system() == 'darwin'
    add_languages('objc')
endif

anvil_includes = []
anvil_cargs = [
    '-DPCRE2_STATIC',
    '-DANVIL_PROJECT_VERSION_STR="@0@"'.format(version)
]
if get_option('renderer')
    anvil_cargs += '-DANVIL_USE_SDL_RENDERER'
endif
if get_option('arch_tuple') != ''
    arch_tuple = get_option('arch_tuple')
else
    arch_tuple = '@0@-@1@'.format(target_machine.cpu_family(), target_machine.system())
endif
anvil_cargs += '-DANVIL_ARCH_TUPLE="@0@"'.format(arch_tuple)
# GCC 15 and later zero only the first member of a union initialized with {0}. Our code expects the whole union,
# for example SDL_Event, to be zero.
add_project_arguments(cc.get_supported_arguments('-fzero-init-padding-bits=unions'), language: 'c')

#===============================================================================
# Linker Settings
#===============================================================================
anvil_link_args = []
anvil_link_whole = []
if host_machine.system() == 'darwin'
    anvil_link_args += ['-framework', 'CoreServices', '-framework', 'Foundation']
endif

#===============================================================================
# Dependencies
#===============================================================================
if not get_option('source-only')
    libm = cc.find_library('m', required : false)
    libdl = cc.find_library('dl', required : false)
    librt = cc.find_library('rt', required : false)

    default_fallback_options = ['warning_level=0', 'werror=false']

    if not use_system_lua and not lua_jit_found
        lua_dep = subproject('lua',
        default_options: default_fallback_options + [
                'default_library=static',
                'line_editing=disabled',
                'interpreter=false'
            ]
        ).get_variable('lua_dep')
    elif not lua_jit_found
        # Lua has no official .pc file
        # so distros come up with their own names
        lua_names = [
            'lua5.4', # Debian
            'lua-5.4', # FreeBSD
            'lua',    # Fedora
            'lua5.3', # Debian
            'lua-5.3', # FreeBSD
            'lua5.2', # Debian
            'lua-5.2', # FreeBSD
        ]

        foreach lua : lua_names
            last_lua = (lua == lua_names[-1] or get_option('wrap_mode') == 'forcefallback')
            lua_dep = dependency(lua, fallback: last_lua ? ['lua', 'lua_dep'] : [], required : false,
                version: '>= 5.2',
                default_options: default_fallback_options + ['default_library=static', 'line_editing=false', 'interpreter=false']
            )
            if lua_dep.found()
                break
            endif

            if last_lua
                # If we could not find lua on the system and fallbacks are disabled
                # try the compiler as a last ditch effort, since Lua has no official
                # pkg-config support.
                lua_dep = cc.find_library('lua', required : true)
            endif
        endforeach
    else
        lua_dep = luajit_dep
        anvil_cargs += '-DLUA_JIT'
    endif

    pcre2_dep = dependency('libpcre2-8', fallback: ['pcre2', 'libpcre2_8'],
        default_options: default_fallback_options + ['default_library=static', 'grep=false', 'test=false']
    )

    if get_option('machine_only')
        subdir('src/headless')
        subdir_done()
    endif

    if get_option('wrap_mode') == 'forcefallback'
        # FreeType's PNG support pulls libpng as a nested fallback. Pre-resolve
        # libpng and zlib as static subprojects so --forcefallback does not
        # leave anvil linked against libpng/zlib dylibs on macOS.
        dependency('zlib', fallback: ['zlib', 'zlib_dep'],
            default_options: default_fallback_options + ['default_library=static']
        )
        dependency('libpng', fallback: ['libpng', 'libpng_dep'],
            default_options: default_fallback_options + ['default_library=static']
        )
    endif

    freetype_dep = dependency('freetype2', fallback: ['freetype2', 'freetype_dep'],
        default_options: default_fallback_options + ['default_library=static', 'zlib=enabled', 'bzip2=disabled', 'png=enabled', 'harfbuzz=disabled', 'brotli=disabled']
    )

    harfbuzz_options = default_fallback_options + [
        'default_library=static',
        'glib=disabled',
        'gobject=disabled',
        'cairo=disabled',
        'chafa=disabled',
        'png=disabled',
        'zlib=disabled',
        'icu=disabled',
        'graphite=disabled',
        'graphite2=disabled',
        'freetype=enabled',
        'fontations=disabled',
        'gdi=disabled',
        'directwrite=disabled',
        'coretext=disabled',
        'harfrust=disabled',
        'kbts=disabled',
        'wasm=disabled',
        'raster=disabled',
        'vector=disabled',
        'gpu=disabled',
        'subset=disabled',
        'tests=disabled',
        'introspection=disabled',
        'docs=disabled',
        'utilities=disabled',
        'benchmark=disabled'
    ]

    if host_machine.system() == 'windows' and get_option('wrap_mode') == 'forcefallback'
        harfbuzz_windows_options = harfbuzz_options + [
            # The app links this archive whole on MinGW. Keep HarfBuzz as
            # regular objects so LTO/PGO builds do not depend on ld's LTO
            # plugin handling inside a whole-archive static library.
            'b_lto=false',
            'b_pgo=off'
        ]
        harfbuzz_subproject = subproject('harfbuzz', default_options: harfbuzz_windows_options)
        harfbuzz_dep = harfbuzz_subproject.get_variable('libharfbuzz_dep')

        # MinGW LTO/PGO static links have failed to extract HarfBuzz API objects
        # from the archive even though libharfbuzz.a is present on the link line.
        anvil_link_whole += harfbuzz_subproject.get_variable('libharfbuzz')
        harfbuzz_anvil_dep = harfbuzz_dep.partial_dependency(
            compile_args: true,
            includes: true,
            sources: true
        )
    else
        harfbuzz_dep = dependency('harfbuzz', fallback: ['harfbuzz', 'libharfbuzz_dep'],
            default_options: harfbuzz_options
        )
        harfbuzz_anvil_dep = harfbuzz_dep
    endif

    # Wallpapers decode with libjpeg-turbo. Its SIMD code needs NASM. Windows builds require it, because the
    # decoder is several times slower without it.
    jpeg_dep = dependency('libjpeg', fallback: ['libjpeg-turbo', 'jpeg_dep'],
        default_options: default_fallback_options + ['default_library=static', 'turbojpeg=disabled',
            'tests=disabled', 'simd=' + (host_machine.system() == 'windows' ? 'enabled' : 'auto')]
    )

    uchardet_dep = dependency('uchardet', fallback: ['uchardet', 'uchardet_dep'],
        default_options: default_fallback_options + ['default_library=static', 'test=false']
    )

    if get_option('wrap_mode') != 'forcefallback'
        sdl_dep = dependency('sdl3')
    else
        cmake = import('cmake')

        sdl_build_type = 'Release'
        if get_option('buildtype') == 'debug'
            sdl_build_type = 'Debug'
        endif

        sdl_x11 = 'ON'
        sdl_wayland = 'ON'
        if host_machine.system() == 'windows' or host_machine.system() == 'darwin'
            sdl_x11 = 'OFF'
            sdl_wayland = 'OFF'
        endif

        sdl_opengl = 'ON'
        sdl_opengles = 'ON'
        if host_machine.system() == 'windows'
            sdl_opengl = 'OFF'
            sdl_opengles = 'OFF'
        endif

        sdl_osx_deploy_target = '10.11'
        if host_machine.system() == 'darwin' and target_machine.cpu_family() == 'aarch64'
            sdl_osx_deploy_target = '11.0'
        endif

        sdl_options = cmake.subproject_options()

        sdl_options.add_cmake_defines({
            'CMAKE_BUILD_TYPE': sdl_build_type,
            'CMAKE_POSITION_INDEPENDENT_CODE': 'ON',
            'CMAKE_OSX_DEPLOYMENT_TARGET': sdl_osx_deploy_target,
            'SDL_DEPS_SHARED': 'ON', 'SDL_SHARED': 'OFF', 'SDL_STATIC': 'ON',
            'SDL_DBUS': 'ON', 'SDL_IBUS': 'ON', 'SDL_AUDIO': 'OFF',
            'SDL_GPU': 'OFF', 'SDL_RPATH': 'OFF', 'SDL_PIPEWIRE': 'OFF',
            'SDL_CAMERA': 'OFF', 'SDL_JOYSTICK': 'OFF', 'SDL_HAPTIC': 'OFF',
            'SDL_HIDAPI': 'OFF', 'SDL_DIALOG': 'ON', 'SDL_POWER': 'OFF',
            'SDL_SENSOR': 'OFF', 'SDL_VULKAN': 'OFF', 'SDL_LIBUDEV': 'ON',
            'SDL_X11': sdl_x11, 'SDL_WAYLAND': sdl_wayland,
            'SDL_TESTS': 'OFF', 'SDL_X11_XTEST': 'OFF',
            'SDL_OPENGL': sdl_opengl, 'SDL_OPENGLES': sdl_opengles,
            'SDL_DIRECTX': 'ON', 'SDL_EXAMPLES': 'OFF',
            'SDL_SYSTEM_ICONV': 'ON', 'SDL_LIBICONV': 'ON',
            'SDL_VENDOR_INFO': 'anvil'
        })

        if host_machine.system() == 'windows'
            # warn about the implications of missing iconv
            if not cc.find_library('iconv', required: false).found()
                warning('LIBICONV not found, various encoding conversions may fail')
            endif
        endif

        sdl = cmake.subproject('sdl3', options: sdl_options)
        sdl_dep = sdl.dependency('SDL3-static')
        add_project_arguments('-DANVIL_SDL_PROCESS_JOB', language: 'c')
        meson.override_dependency('sdl3', sdl_dep)
    endif

    sdl_image = dependency('SDL3_image', 'sdl3-image', fallback: ['sdl3_image', 'sdl3_image_dep'],
        default_options: default_fallback_options + ['default_library=static']
    )

    tree_sitter_dep = subproject('tree-sitter',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_dep')
    anvil_cargs += '-DANVIL_TREE_SITTER_RUNTIME_VERSION="@0@"'.format(tree_sitter_dep.version())
    tree_sitter_c_dep = subproject('tree-sitter-c',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_c_dep')
    tree_sitter_cpp_dep = subproject('tree-sitter-cpp',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_cpp_dep')
    tree_sitter_odin_dep = subproject('tree-sitter-odin',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_odin_dep')
    tree_sitter_kotlin_dep = subproject('tree-sitter-kotlin',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_kotlin_dep')
    tree_sitter_rust_dep = subproject('tree-sitter-rust',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_rust_dep')
    tree_sitter_javascript_dep = subproject('tree-sitter-javascript',
        default_options: default_fallback_options + ['default_library=static']
    ).get_variable('tree_sitter_javascript_dep')
    tree_sitter_typescript_subproject = subproject('tree-sitter-typescript',
        default_options: default_fallback_options + ['default_library=static']
    )
    tree_sitter_typescript_dep = tree_sitter_typescript_subproject.get_variable('tree_sitter_typescript_dep')
    tree_sitter_tsx_dep = tree_sitter_typescript_subproject.get_variable('tree_sitter_tsx_dep')
    tree_sitter_markdown_subproject = subproject('tree-sitter-markdown',
        default_options: default_fallback_options + ['default_library=static']
    )
    tree_sitter_markdown_dep = tree_sitter_markdown_subproject.get_variable('tree_sitter_markdown_dep')
    tree_sitter_markdown_inline_dep = tree_sitter_markdown_subproject.get_variable('tree_sitter_markdown_inline_dep')
    anvil_deps = [lua_dep, sdl_dep, sdl_image, jpeg_dep, freetype_dep, harfbuzz_anvil_dep, pcre2_dep, uchardet_dep, tree_sitter_dep, tree_sitter_c_dep, tree_sitter_cpp_dep, tree_sitter_odin_dep, tree_sitter_kotlin_dep, tree_sitter_rust_dep, tree_sitter_javascript_dep, tree_sitter_typescript_dep, tree_sitter_tsx_dep, tree_sitter_markdown_dep, tree_sitter_markdown_inline_dep, libm, libdl, librt]

    if host_machine.system() == 'windows'
        ghostty_vt_dep = subproject('ghostty').get_variable('ghostty_vt_dep')
        anvil_deps += ghostty_vt_dep
    endif
endif

lua_compat_needed = lua_dep.version() < '5.3.0'

#===============================================================================
# Check for X11 existence to detect scale factor when video driver is x11
#===============================================================================
if host_machine.system() != 'darwin' and cc.find_library('X11', required : false).found()
    anvil_cargs += '-DX11_FOUND'
endif

#===============================================================================
# Install Configuration
#===============================================================================
if get_option('portable') or host_machine.system() == 'windows'
    if host_machine.system() == 'windows'
        configure_file(
            input: 'resources/windows/anvil.exe.manifest.in',
            output: 'anvil.exe.manifest',
            configuration: conf_data
        )
    endif
    install_data('resources/portable/README.md',
        install_dir : anvil_bindir / 'user'
    )
elif get_option('bundle') and host_machine.system() == 'darwin'
    anvil_cargs += '-DMACOS_USE_BUNDLE'
    conf_data.set(
        'CURRENT_YEAR',
        run_command('date', '+%Y', capture: true).stdout().strip()
    )
    install_data('resources/icons/icon.icns', install_dir : 'Contents/Resources')
    configure_file(
        input : 'resources/macos/Info.plist.in',
        output : 'Info.plist',
        configuration : conf_data,
        install : true,
        install_dir : 'Contents'
    )
else
    if host_machine.system() == 'linux'
        install_data('resources/icons/logo.png',
            install_dir : 'share/icons/hicolor/1024x1024/apps',
            rename : 'anvil.png'
        )
        install_data('resources/linux/io.github.dcostap.Anvil.desktop',
            install_dir : 'share/applications'
        )
        install_data('resources/linux/io.github.dcostap.Anvil.appdata.xml',
            install_dir : 'share/metainfo'
        )
    endif
endif

install_subdir('licenses', install_dir : anvil_docdir, strip_directory : true)

install_subdir('data/core' , install_dir : anvil_datadir, exclude_files : 'start.lua')
install_subdir('data/models', install_dir : anvil_datadir)
install_subdir('resources/icons' , install_dir : anvil_datadir)

fs = import('fs')

data_dirs = ['fonts', 'plugins', 'colors', 'widget', 'treesitter', 'tools']
if lua_compat_needed
    data_dirs += ['compat']
endif
foreach data_module : data_dirs
    module_path = 'data' / data_module
    if fs.exists(module_path)
        install_subdir(module_path, install_dir : anvil_datadir)
    else
        install_emptydir(anvil_datadir / data_module)
    endif
endforeach

# Pull extra languages
if get_option('extra_languages')
    subproject('plugins', default_options: ['data_dir='+anvil_datadir])
endif

# Include the plugin manager
if get_option('ppm')
    default_ppm_options = ['data_dir='+anvil_datadir, 'arch_tuple='+arch_tuple]
    if get_option('wrap_mode') == 'forcefallback'
        default_ppm_options += 'prefer_static=true'
    endif
    subproject('ppm', default_options: default_ppm_options)
endif

configured_start = configure_file(
    input : 'data/core/start.lua',
    output : 'start.lua',
    configuration : conf_data,
    install_dir : join_paths(anvil_datadir, 'core'),
)

embedded_runtime = get_option('embedded_runtime')
if embedded_runtime and host_machine.system() != 'windows'
    error('embedded_runtime is only available on Windows')
endif
if embedded_runtime and (use_system_lua or not get_option('jit'))
    error('embedded_runtime requires the bundled LuaJIT runtime')
endif

embedded_runtime_rc = []
conpty_runtime_files = []
if host_machine.system() == 'windows'
    conpty_project = subproject('conpty', default_options: ['data_dir=' + anvil_datadir])
    conpty_runtime_files = conpty_project.get_variable('conpty_runtime_files')
    configure_file(input: conpty_runtime_files[0], output: 'conpty.dll', copy: true)
    configure_file(input: conpty_runtime_files[1], output: 'OpenConsole.exe', copy: true)
endif
if embedded_runtime
    embedded_runtime_python = find_program('python3', 'python')
    embedded_runtime_command = [
        embedded_runtime_python,
        files('scripts/generate-embedded-runtime.py'),
        '--source-root', anvil_source_root,
        '--start-file', '@INPUT0@',
        '--vmdef-file', '@INPUT1@',
        '--output', '@OUTPUT0@',
        '--resource-script', '@OUTPUT1@',
        '--conpty-dll', conpty_runtime_files[0],
        '--conpty-host', conpty_runtime_files[1],
    ]
    if get_option('extra_languages')
        embedded_runtime_command += '--extra-languages'
    endif
    embedded_runtime_archive = custom_target(
        'anvil-embedded-runtime',
        input : [configured_start, luajit_vmdef] + conpty_runtime_files,
        output : ['anvil-runtime.bin', 'embedded-runtime.rc'],
        command : embedded_runtime_command,
        build_by_default : true,
        build_always_stale : true,
    )
    embedded_runtime_rc = embedded_runtime_archive[1]
endif

if not get_option('source-only')
    subdir('src')
    render_perf_test_python = find_program('python3', 'python')
    test('embedded-runtime', render_perf_test_python,
        args : [anvil_source_root / 'tests/tools/test_embedded_runtime.py', '-v'],
        env : anvil_test_env,
        suite : 'anvil',
        timeout : 60,
    )
    test('render-perf-harness', render_perf_test_python,
        args : [anvil_source_root / 'tests/tools/test_render_perf_harness.py', '-v'],
        env : anvil_test_env,
        suite : 'anvil',
        timeout : 60,
    )
    test('scenario-harness', render_perf_test_python,
        args : ['-m', 'unittest', 'tests.tools.test_perf_diagnostics',
                'tests.tools.test_completion_scenarios',
                'tests.tools.test_response_latency.ResponseBudgetTests', '-v'],
        workdir : anvil_source_root,
        env : anvil_test_env,
        suite : 'anvil',
        timeout : 60,
    )
    test('benchmark-memory', render_perf_test_python,
        args : [anvil_source_root / 'tests/tools/test_benchmark_memory.py', '-v'],
        env : anvil_test_env,
        suite : 'anvil',
        timeout : 60,
    )
    test('subproject-sync', subproject_python,
        args : [anvil_source_root / 'tests/tools/test_subproject_sync.py', '-v'],
        env : anvil_test_env,
        suite : 'anvil',
        timeout : 180,
    )
    if host_machine.system() == 'windows'
        test('release-update', find_program('powershell.exe'),
            args : ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                    anvil_source_root / 'tests/tools/release-update-test.ps1'],
            env : anvil_test_env,
            suite : 'anvil',
            timeout : 120,
        )
        test('release-update-launch', find_program('powershell.exe'),
            args : ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                    anvil_source_root / 'tests/tools/dev-update-launch-test.ps1', '-LauncherKind', 'release'],
            env : anvil_test_env,
            suite : 'anvil',
            timeout : 120,
        )
        test('dev-update-launch', find_program('powershell.exe'),
            args : ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
                    anvil_source_root / 'tests/tools/dev-update-launch-test.ps1'],
            env : anvil_test_env,
            suite : 'anvil',
            timeout : 120,
        )
    endif
endif
