anvil_sources = [
    'file_trash.c',
    'api/api.c',
    'api/dirmonitor.c',
    'api/renderer.c',
    'api/renwindow.c',
    'api/regex.c',
    'api/line_search.c',
    'api/system.c',
    'api/process.c',
    'api/channel.c',
    'api/thread.c',
    'api/memory_stats.c',
    'memory_stats.c',
    'api/shmem.c',
    'api/canvas.c',
    'api/utf8.c',
    'api/tokenizer.c',
    'api/treesitter.c',
    'api/fuzzy.c',
    'api/layout_rows.c',
    'api/worker_pool.c',
    'api/keyboard.c',
    'api/sql_server.c',
    'sql_context.c',
    'sql_server.c',
    'sql_query.c',
    'sql_batch.c',
    'sql_format.c',
    'sql_definition.c',
    'fuzzy.c',
    'git_status_index.c',
    'worker_pool.c',
    'image_decode.c',
    'shutdown_diagnostics.c',
    'markdown_parser.c',
    'markdown_extensions.c',
    'project_file_manifest.c',
    'markdown_vault_index.c',
    'language_detector.c',
    'treesitter/languages.c',
    'treesitter/project_file.c',
    'treesitter/project_index.c',
    'treesitter/query_cache.c',
    'treesitter/service.c',
    'markdown_delimiters.c',
    'treesitter/memory.c',
    'treesitter/snapshot.c',
    'tokenizer/arena.c',
    'tokenizer/regex.c',
    'tokenizer/lutf8.c',
    'api/encoding.c',
    'api/diff.c',
    'diff_engine.cpp',
    'api/utils/lxlauxlib.c',
    'arena_allocator.c',
    'custom_events.c',
    'system_events.c',
    'key_text.c',
    'win32_single_instance.c',
    'surface_protocol.c',
    'hosted_surface.c',
    'window_backend.c',
    'input_latency_probe.c',
    'anvil_shell.c',
    'file_drag.c',
    'alt_navigation.c',
    'shell_launch.c',
    'shell_state.c',
    'shell_adoption.c',
    'project_sidebar.c',
    'project_sidebar_scan.c',
    'sidebar_registry_watch.c',
    'process_exit.c',
    'resize_diagnostics.c',
    'renderer.c',
    'mapped_file.c',
    'image_scale.c',
    'display_packet.c',
    'renwindow.c',
    'rencache.c',
    'main.c',
]

if lua_jit_found
    anvil_sources += 'ffiexports.c'
    # Export all local symbols for LuaJIT FFI Access
    if host_machine.system() != 'windows' and host_machine.system() != 'darwin'
        # reminder: on mingw the valid flag is -Wl,--export-all-symbols
        anvil_link_args += '-Wl,--export-dynamic'
    elif host_machine.system() == 'darwin'
        # macOS export dynamic symbols option slightly different
        anvil_link_args += '-Wl,-export_dynamic'
    endif
endif

dirmonitor_backends = get_option('dirmonitor_backends')

if dirmonitor_backends.length() == 0
    if cc.has_function('inotify_init', prefix : '#include<sys/inotify.h>')
        dirmonitor_backends += 'inotify'
    endif

    if host_machine.system() == 'darwin' and cc.check_header('CoreServices/CoreServices.h')
        dirmonitor_backends += 'fsevents'
    endif

    if cc.has_function('kqueue', prefix : '#include<sys/event.h>')
        dirmonitor_backends += 'kqueue'
    endif

    if cc.has_function('create_inode_watcher', prefix : '#include<fcntl.h>')
        dirmonitor_backends += 'inodewatcher'
    endif

    if dependency('libkqueue', required : false, method: 'pkg-config').found()
        dirmonitor_backends += 'kqueue'
    endif

    if host_machine.system() == 'windows'
        dirmonitor_backends += 'win32'
    endif

    dirmonitor_backends += 'dummy'
endif

foreach backend : dirmonitor_backends
    if backend == 'inotify'
        anvil_sources += 'api' / 'dirmonitor' / 'inotify.c'
        anvil_cargs += '-DDIRMONITOR_INOTIFY'
    elif backend == 'fsevents'
        anvil_sources += 'api' / 'dirmonitor' / 'fsevents.c'
        anvil_cargs += '-DDIRMONITOR_FSEVENTS'
    elif backend == 'kqueue'
        anvil_sources += 'api' / 'dirmonitor' / 'kqueue.c'
        libkqueue_dep = dependency('libkqueue', required : false, method: 'pkg-config')
        if libkqueue_dep.found()
            anvil_deps += libkqueue_dep
        endif
        anvil_cargs += '-DDIRMONITOR_KQUEUE'
    elif backend == 'inodewatcher'
        add_languages('cpp')
        anvil_sources += 'api' / 'dirmonitor' / 'inodewatcher.cpp'
        anvil_cargs += '-DDIRMONITOR_INODEWATCHER'
    elif backend == 'win32'
        anvil_sources += 'api' / 'dirmonitor' / 'win32.c'
        anvil_cargs += '-DDIRMONITOR_WIN32'
    elif backend == 'dummy'
        anvil_sources += 'api' / 'dirmonitor' / 'dummy.c'
        anvil_cargs += '-DDIRMONITOR_DUMMY'
    else
        error('Unknown dirmonitor backend @0@'.format(backend))
    endif
endforeach

summary('dirmonitor backends', dirmonitor_backends)

# luajit compatibility files
if lua_compat_needed
    anvil_sources += [
        'compat/liolib.c',
        'compat/lstrlib.c',
        'compat/ltablib.c',
        'compat/lutf8lib.c'
    ]

    if not lua_jit_found
        anvil_sources += 'compat/ljbitlib.c'
    endif
endif

message('lua-compat-5.3 needed: @0@'.format(lua_compat_needed))

anvil_rc = []
if host_machine.system() == 'windows'
    windows = import('windows')
    d3dcompiler_dep = cc.find_library('d3dcompiler', required: true)
    d3d11_shader_compiler = executable(
        'd3d11_shader_compiler',
        'd3d11_shader_compiler.c',
        dependencies: d3dcompiler_dep,
    )
    d3d11_quad_shader = custom_target(
        'd3d11_quad_shader',
        input: 'd3d11_quad.hlsl',
        output: 'd3d11_quad_shader.h',
        command: [d3d11_shader_compiler, '@INPUT@', '@OUTPUT@'],
    )
    shell_compose_shader = custom_target(
        'shell_compose_shader',
        input: 'shell_compose.hlsl',
        output: 'shell_compose_shader.h',
        command: [d3d11_shader_compiler, '@INPUT@', '@OUTPUT@', 'shell_compose'],
    )
    anvil_sources += [
        'win32_frame.c',
        'win32_clipboard.c',
        'd3d11_backend.c',
        d3d11_quad_shader,
        shell_compose_shader,
        'api/terminal_native.c',
        'api/terminal_link.c',
        'ipc_pipe.c',
        'conpty.c',
        'terminal_model.c',
        'terminal_page.c',
        'terminal_snapshot.c',
        'terminal_host.c',
        'process_identity.c',
        'terminal_recovery.c',
        'session_end.c',
        'shared_file.c',
        'terminal_contrast.c',
    ]
    terminal_replay_test = executable('terminal_replay_test',
        '../tests/native/terminal_replay_test.c', 'terminal_model.c', 'terminal_snapshot.c', 'memory_stats.c',
        dependencies: [ghostty_vt_dep, sdl_dep, sdl_image],
    )
    if embedded_runtime
        anvil_sources += 'embedded_runtime.c'
        anvil_cargs += '-DANVIL_EMBEDDED_RUNTIME'
        anvil_deps += dependency(
            'zlib',
            fallback: ['zlib', 'zlib_dep'],
            default_options: default_fallback_options + ['default_library=static']
        )
        anvil_rc += windows.compile_resources(
            embedded_runtime_rc,
        )
    endif
    anvil_deps += cc.find_library('dwmapi', required: true)
    anvil_deps += cc.find_library('d3d11', required: true)
    anvil_deps += cc.find_library('dxgi', required: true)
    anvil_deps += cc.find_library('dxguid', required: true)
    anvil_deps += cc.find_library('shell32', required: true)
    anvil_deps += cc.find_library('shlwapi', required: true)
    anvil_deps += cc.find_library('ole32', required: true)
    anvil_deps += cc.find_library('uuid', required: true)
    anvil_deps += cc.find_library('crypt32', required: true)
    anvil_deps += cc.find_library('odbc32', required: true)
    anvil_rc += windows.compile_resources('../resources/icons/icon.rc',
        depend_files : files('../resources/icons/icon.ico')
    )
    anvil_rc += windows.compile_resources('../resources/windows/manifest.rc')
    # The shell draws its own text in the Sidebar's typeface.
    anvil_rc += windows.compile_resources('../resources/windows/ui_font.rc',
        depend_files : files('../data/fonts/FiraSans-Regular.ttf')
    )

    # solve missing symbols when building from sdl3 cmake subproject
    if sdl_dep.type_name() == 'internal'
        anvil_deps += cc.find_library('winmm', required : true)
        anvil_deps += cc.find_library('imm32', required: true)
        anvil_deps += cc.find_library('setupapi', required: true)
        anvil_deps += cc.find_library('version', required: true)
        anvil_deps += cc.find_library('iconv', required: false)
    endif

    if cc.get_id() == 'gcc' and get_option('b_pgo') == 'generate'
        # MinGW GCC does not always inject libgcov for static PGO links.
        anvil_deps += cc.find_library('gcov', required: true)
    endif
elif host_machine.system() == 'darwin'
    anvil_sources += 'bundle_open.m'

    # solve missing symbols when building from sdl3 cmake subproject
    if sdl_dep.type_name() == 'internal'
        anvil_link_args += [
            '-framework', 'Carbon',
            '-framework', 'CoreFoundation',
            '-framework', 'Metal',
            '-framework', 'AppKit',
            '-framework', 'CoreVideo',
            '-framework', 'IOKit',
            '-framework', 'UniformTypeIdentifiers'
        ]
    endif
endif

anvil_includes += include_directories('.')

anvil_test_env = environment()
anvil_test_env.set('SDL_VIDEO_DRIVER', 'dummy')
if host_machine.system() == 'windows'
    # Resolve optional integration tools before the test PATH is restricted.
    foreach tool : ['node', 'pi']
        program = find_program(tool, required: false)
        if program.found()
            anvil_test_env.set('ANVIL_TEST_' + tool.to_upper(), program.full_path())
        endif
    endforeach
    # Keep Meson failure output printable on machines with non-ASCII or hidden
    # characters in PATH while preserving tools used by runtime tests.
    anvil_test_env.set('PATH', [
        'C:/msys64/mingw64/bin',
        # Git's public launcher works with both its MinGW and UCRT layouts.
        'C:/Program Files/Git/cmd',
        'C:/Program Files/Git/usr/bin',
        'C:/msys64/usr/bin',
        'C:/Python312',
        'C:/Python312/Scripts',
        'C:/Windows/system32',
        'C:/Windows',
        'C:/Windows/System32/Wbem',
        'C:/Windows/System32/WindowsPowerShell/v1.0',
        'C:/Windows/System32/OpenSSH',
    ])
endif

fuzzy_test = executable('fuzzy_test',
    ['../tests/native/fuzzy_test.c', 'fuzzy.c'],
    include_directories: anvil_includes,
    c_args: anvil_cargs,
)
if host_machine.system() == 'windows'
    sidebar_watch_test = executable('sidebar_watch_test',
        ['../tests/native/sidebar_registry_watch_test.c', 'sidebar_registry_watch.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep], c_args: anvil_cargs)
    test('sidebar-watch', sidebar_watch_test, env: anvil_test_env, suite: 'anvil')
    process_exit_test = executable('process_exit_test',
        ['../tests/native/process_exit_test.c', 'process_exit.c'],
        include_directories: anvil_includes, c_args: anvil_cargs)
    test('process-exit', process_exit_test, env: anvil_test_env, suite: 'anvil', is_parallel: false)
    shell_state_test = executable('shell_state_test',
        ['../tests/native/shell_state_test.c', 'shell_state.c', 'shell_adoption.c', 'shell_launch.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep], c_args: anvil_cargs)
    test('shell-state', shell_state_test, env: anvil_test_env, suite: 'anvil')
    surface_log_test = executable('surface_log_test',
        ['../tests/native/surface_log_test.c', 'surface_protocol.c', 'shell_launch.c', 'memory_stats.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep], c_args: anvil_cargs)
    test('surface-log', surface_log_test, env: anvil_test_env, suite: 'anvil')
    test('terminal-replay', terminal_replay_test, env: anvil_test_env, suite: 'anvil')
endif
test('fuzzy', fuzzy_test, env: anvil_test_env)

sql_context_test = executable('sql_context_test',
    ['../tests/native/sql_context_test.c', 'sql_context.c'],
    include_directories: include_directories('.'))
test('sql-context', sql_context_test, env: anvil_test_env, suite: 'anvil')
terminal_page_test = executable('terminal_page_test',
    ['../tests/native/terminal_page_test.c', 'terminal_page.c'])
test('terminal-page', terminal_page_test, env: anvil_test_env, suite: 'anvil')
sql_batch_test = executable('sql_batch_test',
    ['../tests/native/sql_batch_test.c', 'sql_batch.c'],
    include_directories: include_directories('.'))
test('sql-batch', sql_batch_test, env: anvil_test_env, suite: 'anvil')
sql_format_test = executable('sql_format_test',
    ['../tests/native/sql_format_test.c', 'sql_format.c'],
    include_directories: include_directories('.'))
test('sql-format', sql_format_test, env: anvil_test_env, suite: 'anvil')
if host_machine.system() == 'windows'
    sql_server_integration = executable('sql_server_integration',
        ['../tests/native/sql_server_integration.c', 'sql_server.c', 'sql_query.c', 'sql_batch.c'],
        include_directories: include_directories('.'), dependencies: [cc.find_library('odbc32')])
endif

project_sidebar_test = executable('project_sidebar_test',
    ['../tests/native/project_sidebar_test.c', 'project_sidebar.c'],
    include_directories: include_directories('.'), dependencies: [lua_dep])
test('project-sidebar', project_sidebar_test, env: anvil_test_env, suite: 'anvil')

font_raster_test = executable('font_raster_test',
    ['../tests/native/font_raster_test.c'],
    include_directories: anvil_includes,
    c_args: anvil_cargs,
)
test('font-raster', font_raster_test, env: anvil_test_env)

image_scale_test = executable('image_scale_test',
    ['../tests/native/image_scale_test.c', 'image_scale.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('image-scale', image_scale_test, env: anvil_test_env, suite: 'anvil')

image_decode_test = executable('image_decode_test',
    ['../tests/native/image_decode_test.c', 'image_decode.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep, jpeg_dep],
    c_args: anvil_cargs,
)
test('image-decode', image_decode_test, args: [files('../data/core/assets/wallpaper.jpg')],
    env: anvil_test_env, suite: 'anvil')

display_scale_test = executable('display_scale_test',
    ['../tests/native/display_scale_test.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('display-scale', display_scale_test, env: anvil_test_env, suite: 'anvil')

prepared_projects_test = executable('prepared_projects_test',
    ['../tests/native/prepared_projects_test.c'],
    include_directories: anvil_includes,
    c_args: anvil_cargs,
)
test('prepared-projects', prepared_projects_test, env: anvil_test_env, suite: 'anvil')

drop_events_test = executable('drop_events_test',
    ['../tests/native/drop_events_test.c', 'system_events.c', 'resize_diagnostics.c', 'input_latency_probe.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('drop-events', drop_events_test, env: anvil_test_env)

key_text_test = executable('key_text_test',
    ['../tests/native/key_text_test.c', 'key_text.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('key-text', key_text_test, env: anvil_test_env, suite: 'anvil')

alt_navigation_test = executable('alt_navigation_test',
    ['../tests/native/alt_navigation_test.c', 'alt_navigation.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('alt-navigation', alt_navigation_test, env: anvil_test_env, suite: 'anvil')

file_drag_test_deps = [sdl_dep]
if host_machine.system() == 'windows'
    file_drag_test_deps += [cc.find_library('shell32'), cc.find_library('ole32'), cc.find_library('uuid')]
endif
file_drag_test = executable('file_drag_test',
    ['../tests/native/file_drag_test.c', 'file_drag.c'],
    include_directories: anvil_includes,
    dependencies: file_drag_test_deps,
    c_args: anvil_cargs,
)
test('file-drag', file_drag_test, env: anvil_test_env, suite: 'anvil')

launch_mode_test = executable('launch_mode_test',
    ['../tests/native/launch_mode_test.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('launch-mode', launch_mode_test, env: anvil_test_env, suite: 'anvil')

terminal_recovery_test = executable('terminal_recovery_test',
    ['../tests/native/terminal_recovery_test.c', 'terminal_recovery.c'],
    include_directories: anvil_includes,
    c_args: anvil_cargs,
)
test('terminal-recovery', terminal_recovery_test, env: anvil_test_env, suite: 'anvil')

machine_frame_test = executable('machine_frame_test',
    ['../tests/native/machine_frame_test.c', 'machine_frame.c'],
    include_directories: anvil_includes,
    c_args: anvil_cargs,
)
test('machine-frame', machine_frame_test, env: anvil_test_env, suite: 'anvil')

if host_machine.system() == 'windows'
    keymap_layout_test = executable('keymap_layout_test',
        ['../tests/native/keymap_layout_test.c', 'key_text.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep], c_args: anvil_cargs)
    test('keymap-layout', keymap_layout_test, env: anvil_test_env, suite: 'anvil')

    shared_file_test = executable('shared_file_test',
        ['../tests/native/shared_file_test.c', 'shared_file.c'],
        include_directories: anvil_includes, dependencies: [cc.find_library('user32')], c_args: anvil_cargs)
    test('shared-file', shared_file_test, env: anvil_test_env, suite: 'anvil')

    sidebar_scan_test = executable('sidebar_scan_test',
        ['../tests/native/project_sidebar_scan_test.c', 'project_sidebar.c', 'project_sidebar_scan.c', 'process_identity.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep, lua_dep], c_args: anvil_cargs)
    test('sidebar-scan', sidebar_scan_test, env: anvil_test_env, suite: 'anvil')
    ipc_pipe_test = executable('ipc_pipe_test',
        ['../tests/native/ipc_pipe_test.c', 'ipc_pipe.c'],
        include_directories: anvil_includes, dependencies: [sdl_dep], c_args: anvil_cargs)
    test('ipc-pipe', ipc_pipe_test, env: anvil_test_env, suite: 'anvil')
    hosted_routing_test = executable('hosted_routing_test',
        ['../tests/native/hosted_routing_test.c', 'hosted_surface.c', 'surface_protocol.c', 'memory_stats.c', 'process_exit.c',
         'ipc_pipe.c', 'system_events.c', 'custom_events.c', 'resize_diagnostics.c', 'input_latency_probe.c',
         'shell_adoption.c', 'shell_launch.c', 'shell_state.c'],
        include_directories: anvil_includes,
        dependencies: [sdl_dep],
        c_args: anvil_cargs,
    )
    test('hosted-routing', hosted_routing_test, env: anvil_test_env, suite: 'anvil')
    test('hosted-loss-invalid', hosted_routing_test, args: ['loss-invalid'], env: anvil_test_env, suite: 'anvil')
    test('hosted-loss-disconnect', hosted_routing_test, args: ['loss-disconnect'], env: anvil_test_env, suite: 'anvil')
    test('hosted-motion-stall', hosted_routing_test, args: ['motion'], env: anvil_test_env, suite: 'anvil')
    test('hosted-dialogs', hosted_routing_test, args: ['dialogs'], env: anvil_test_env, suite: 'anvil')
    test('hosted-ping', hosted_routing_test, args: ['ping'], env: anvil_test_env, suite: 'anvil')
    test('sidebar-page-drop', hosted_routing_test, args: ['sidebar-drop'], env: anvil_test_env, suite: 'anvil')
    test('sidebar-change-drop', hosted_routing_test, args: ['sidebar-change-drop'], env: anvil_test_env, suite: 'anvil')
    test('sidebar-arguments', hosted_routing_test, args: ['sidebar-arguments'], env: anvil_test_env, suite: 'anvil')
    test('latency-watermark', hosted_routing_test, args: ['probe-gap'], env: anvil_test_env, suite: 'anvil')
endif

git_status_index_test = executable('git_status_index_test',
    ['../tests/native/git_status_index_test.c', 'git_status_index.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('git-status-index', git_status_index_test, env: anvil_test_env)

project_file_manifest_test = executable('project_file_manifest_test',
    ['../tests/native/project_file_manifest_test.c', 'project_file_manifest.c'],
    include_directories: anvil_includes,
    dependencies: [sdl_dep],
    c_args: anvil_cargs,
)
test('project-file-manifest', project_file_manifest_test, env: anvil_test_env)

markdown_vault_index_test = executable('markdown_vault_index_test',
    [
        '../tests/native/markdown_vault_index_test.c',
        'memory_stats.c',
        'treesitter/memory.c',
        'fuzzy.c',
        'project_file_manifest.c',
        'markdown_vault_index.c',
        'markdown_parser.c',
        'treesitter/languages.c',
        'treesitter/snapshot.c',
    ],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, tree_sitter_c_dep, tree_sitter_cpp_dep, tree_sitter_odin_dep, tree_sitter_kotlin_dep, tree_sitter_rust_dep, tree_sitter_javascript_dep, tree_sitter_typescript_dep, tree_sitter_tsx_dep, tree_sitter_markdown_dep, tree_sitter_markdown_inline_dep, sdl_dep],
    c_args: anvil_cargs,
)
test('markdown-vault-index', markdown_vault_index_test, env: anvil_test_env)

# The worker pool reads saved Terminal screens on Windows.
worker_pool_terminal_sources = []
worker_pool_terminal_deps = []
if host_machine.system() == 'windows'
    worker_pool_terminal_sources = ['terminal_model.c', 'terminal_snapshot.c']
    worker_pool_terminal_deps = [ghostty_vt_dep, sdl_image]
endif
worker_pool_test = executable('worker_pool_test',
    worker_pool_terminal_sources + [
        '../tests/native/worker_pool_test.c',
        'memory_stats.c',
        'treesitter/memory.c',
        'worker_pool.c',
        'image_decode.c',
        'shutdown_diagnostics.c',
        'fuzzy.c',
        'git_status_index.c',
        'project_file_manifest.c',
        'markdown_vault_index.c',
        'markdown_parser.c',
        'markdown_extensions.c',
        'language_detector.c',
        'treesitter/languages.c',
        'treesitter/project_file.c',
        'treesitter/project_index.c',
        'treesitter/query_cache.c',
        'treesitter/service.c',
        'markdown_delimiters.c',
        'treesitter/snapshot.c',
        'custom_events.c',
    ],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, tree_sitter_c_dep, tree_sitter_cpp_dep, tree_sitter_odin_dep, tree_sitter_kotlin_dep, tree_sitter_rust_dep, tree_sitter_javascript_dep, tree_sitter_typescript_dep, tree_sitter_tsx_dep, tree_sitter_markdown_dep, tree_sitter_markdown_inline_dep, sdl_dep, lua_dep, pcre2_dep, jpeg_dep] + worker_pool_terminal_deps,
    c_args: anvil_cargs,
)
test('worker_pool', worker_pool_test, env: anvil_test_env)

language_detector_test = executable('language_detector_test',
    [
        '../tests/native/language_detector_test.c',
        'language_detector.c',
    ],
    include_directories: anvil_includes,
    dependencies: [sdl_dep, libm],
)

test('language_detector', language_detector_test,
    args: files('../data/models/betlang-source-student-q4.bin'),
    env: anvil_test_env,
)

treesitter_test = executable('treesitter_test',
    [
        '../tests/native/treesitter_test.c',
        'memory_stats.c',
        'treesitter/memory.c',
        'treesitter/languages.c',
        'treesitter/service.c',
        'markdown_delimiters.c',
        'treesitter/snapshot.c',
        'custom_events.c',
    ],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, tree_sitter_c_dep, tree_sitter_cpp_dep, tree_sitter_odin_dep, tree_sitter_kotlin_dep, tree_sitter_rust_dep, tree_sitter_javascript_dep, tree_sitter_typescript_dep, tree_sitter_tsx_dep, tree_sitter_markdown_dep, tree_sitter_markdown_inline_dep, sdl_dep, lua_dep, pcre2_dep],
    c_args: anvil_cargs,
)
test('treesitter', treesitter_test, env: anvil_test_env)

memory_stats_test = executable('memory_stats_test',
    ['../tests/native/memory_stats_test.c', 'memory_stats.c', 'treesitter/memory.c',
     'treesitter/snapshot.c', 'treesitter/project_file.c', 'treesitter/project_index.c', 'fuzzy.c'],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, tree_sitter_c_dep, sdl_dep],
    c_args: anvil_cargs,
)
test('memory-stats', memory_stats_test, env: anvil_test_env)

markdown_parser_test = executable('markdown_parser_test',
    [
        '../tests/native/markdown_parser_test.c',
        'memory_stats.c',
        'treesitter/memory.c',
        'markdown_parser.c',
        'treesitter/languages.c',
        'treesitter/snapshot.c',
    ],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, tree_sitter_c_dep, tree_sitter_cpp_dep, tree_sitter_odin_dep, tree_sitter_kotlin_dep, tree_sitter_rust_dep, tree_sitter_javascript_dep, tree_sitter_typescript_dep, tree_sitter_tsx_dep, tree_sitter_markdown_dep, tree_sitter_markdown_inline_dep, sdl_dep],
    c_args: anvil_cargs,
)
test('markdown_parser', markdown_parser_test, env: anvil_test_env)

markdown_extensions_test = executable('markdown_extensions_test',
    [
        '../tests/native/markdown_extensions_test.c',
        'memory_stats.c',
        'markdown_extensions.c',
        'treesitter/snapshot.c',
    ],
    include_directories: anvil_includes,
    dependencies: [tree_sitter_dep, sdl_dep],
    c_args: anvil_cargs,
)
test('markdown_extensions', markdown_extensions_test, env: anvil_test_env)

# load and configure linenoise
if get_option('repl_history')
    if lua_jit_found
        linenoise_jit = 'jit=true'
    else
        linenoise_jit = 'jit=false'
    endif
    anvil_deps += subproject('linenoise',
        default_options: default_fallback_options + [
            'default_library=static', linenoise_jit
        ]
    ).get_variable('linenoise_dep')
    anvil_cargs += '-DANVIL_REPL_HISTORY'
endif

# enable networking support
if get_option('net')
    anvil_deps += dependency('SDL3_net', 'sdl3-net', fallback: ['sdl3_net', 'sdl3_net_dep'],
        default_options: default_fallback_options + ['default_library=static']
    )

    use_system_mbedtls = get_option('wrap_mode') != 'forcefallback'

    mbedtls_dep = disabler()
    mbedx509_dep = disabler()
    tfpsacrypto_dep = disabler()
    system_mbedtls_ok = false

    if use_system_mbedtls
        mbedtls_dep = dependency('mbedtls', version: '>=4.0.0', required: false)
        mbedx509_dep = dependency('mbedx509', version: '>=4.0.0', required: false)
        tfpsacrypto_dep = dependency('tfpsacrypto', required: false)
        system_mbedtls_ok = mbedtls_dep.found() and mbedx509_dep.found() and tfpsacrypto_dep.found()
    endif

    if not use_system_mbedtls or not system_mbedtls_ok
        mbedtls = subproject('mbedtls',
            default_options: default_fallback_options + ['default_library=static']
        )
        mbedtls_dep = mbedtls.get_variable('mbedtls_dep')
        mbedx509_dep = mbedtls.get_variable('mbedx509_dep')
        tfpsacrypto_dep = mbedtls.get_variable('tfpsacrypto_dep')
    endif

    anvil_deps += [mbedtls_dep, mbedx509_dep, tfpsacrypto_dep]
    anvil_deps += subproject('qrcodegen').get_variable('qr_dep')

    anvil_sources += ['api/net.c', 'api/machine.c', 'machine_frame.c', 'machine_tls.c', 'tcp_listeners.c']
    if host_machine.system() == 'windows'
        anvil_deps += cc.find_library('iphlpapi', required: true)
    endif
    anvil_cargs += '-DANVIL_NET'
endif

anvil_exe = executable('anvil',
    anvil_sources + anvil_rc,
    include_directories: anvil_includes,
    dependencies: anvil_deps,
    c_args: anvil_cargs,
    objc_args: anvil_cargs,
    link_args: anvil_link_args,
    link_whole: anvil_link_whole,
    install_dir: anvil_bindir,
    install: true,
    win_subsystem: 'windows',
)

if host_machine.system() == 'windows'
    test('sql-server-integration', find_program('powershell.exe'),
        args: ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', files('../tests/sql-server-integration.ps1'), '-Probe', sql_server_integration, '-Editor', anvil_exe],
        env: anvil_test_env, suite: 'anvil', timeout: 180)
endif

if embedded_runtime
    standalone_runtime_powershell = find_program('powershell')
    test(
        'standalone-runtime',
        standalone_runtime_powershell,
        args: [
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', files('../tests/gui/smoke/standalone-runtime-test.ps1'),
            '-AnvilExe', anvil_exe.full_path(),
        ],
        depends: anvil_exe,
        suite: 'anvil',
        timeout: 60,
        is_parallel: false,
    )
endif

if host_machine.system() == 'windows' and not embedded_runtime
    executable('anvil',
        anvil_sources + anvil_rc,
        include_directories: anvil_includes,
        dependencies: anvil_deps,
        c_args: anvil_cargs,
        objc_args: anvil_cargs,
        link_args: anvil_link_args,
        link_whole: anvil_link_whole,
        name_suffix: 'com',
        install_dir: anvil_bindir,
        install: true,
        win_subsystem: 'console',
    )
endif

lua_test_runner = files('../tests/run-lua-tests.sh')
lua_test_shell = find_program('bash', 'sh')

test('lua-runtime', lua_test_shell,
    args: [
        lua_test_runner,
        anvil_build_root,
        anvil_source_root,
        anvil_exe.full_path(),
        'tests/lua/runtime',
        'lua-runtime',
    ],
    env: anvil_test_env,
    depends: anvil_exe,
    timeout: 900,
    is_parallel: false,
)

test('lua-ui', lua_test_shell,
    args: [
        lua_test_runner,
        anvil_build_root,
        anvil_source_root,
        anvil_exe.full_path(),
        'tests/lua/ui',
        'lua-ui',
    ],
    env: anvil_test_env,
    depends: anvil_exe,
    timeout: 900,
    is_parallel: false,
)

test('terminal-native-perf', lua_test_shell,
    args: [
        lua_test_runner,
        anvil_build_root,
        anvil_source_root,
        anvil_exe.full_path(),
        'tests/lua/benchmarks/terminal.lua',
        'terminal-native-perf',
    ],
    env: anvil_test_env,
    depends: anvil_exe,
    timeout: 60,
    is_parallel: false,
)
