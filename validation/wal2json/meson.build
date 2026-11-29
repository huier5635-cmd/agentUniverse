wal2json_sources = files('wal2json.c')

if host_system == 'windows'
  wal2json_sources += rc_lib_gen.process(win32ver_rc, extra_args: [
    '--NAME', 'wal2json',
    '--FILEDESC', 'wal2json - logical decoding output plugin',])
endif

wal2json = shared_module('wal2json',
  wal2json_sources,
  kwargs: contrib_mod_args,
)
contrib_targets += wal2json
