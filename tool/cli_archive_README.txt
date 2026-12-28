ApiWorkbench command-line runner @VERSION@ (@PLATFORM@)

apiworkbench-cli runs an ApiWorkbench workspace export or a Postman
collection without the app, for CI. Options follow Newman.

Install
  Put the bin folder of this archive on your PATH, or call the program by its
  path. Keep bin, lib and assets together: the program loads its native
  library from ../lib and the files its script engine needs from ../assets/js
  next to itself. The folder can be anywhere.

Use
  apiworkbench-cli run collection.json -e env.json -r cli,junit \
    --reporter-junit-export results.xml

  apiworkbench-cli --help
  apiworkbench-cli run --help

Exit codes: 0 all checks passed, 1 a check failed, 2 wrong arguments or a
run that cannot start (an unreadable file, or scripts without their engine).

Docs:    https://github.com/Dhiva-Labs/ApiWorkbench#command-line-runner
CI use:  https://github.com/Dhiva-Labs/ApiWorkbench/tree/main/docs/ci
Licence: see LICENSE (MIT)
