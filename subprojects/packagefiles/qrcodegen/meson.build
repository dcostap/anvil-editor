project('qrcodegen', 'c', version: '1.8.0')
qr_headers = include_directories('c')
qr_lib = static_library('qrcodegen', 'c/qrcodegen.c', include_directories: qr_headers)
qr_dep = declare_dependency(link_with: qr_lib, include_directories: qr_headers)
