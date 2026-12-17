---
name: want-python
description: Run and test locked Python projects with Want's pinned uv and CPython environments.
---

# Run a locked Python project

[Want CLI](./../../../SKILL.md) · [Target basics](./../../build/SKILL.md)

## Prepare dependencies and capture a test report

Import these packages in your planning file:

```spore
build = (#import "want:build")
python = (#import "want:lang/python")
```

Declare `pyproject.toml`, `uv.lock`, source files, tests, and assets in `.input`.
Inside `.do`, let `src` be the project-root filesystem and `pkgHash` its
reviewed `B256` virtual-environment fingerprint:

```spore
pctx = (python.new ctx.jobs (build.budget ctx.jobs)
	python.x86_64_linux python.UV_LATEST python.PYTHON_LATEST)
venv = (python.pkg pctx src pkgHash)
ready = (python.withVenv pctx venv)
res = (python.sh ready src "set -e; python3 -m unittest discover > /out/report.txt 2>&1")
_ = (python.checkExit (res 0))
(build.fileAt ctx.jobs ((res 1) 1) "report.txt")
```

If saved as `report.txt.want`, read it with:

```sh
want cat report.txt
```

`pkg` runs `uv sync --frozen` as a checked download. A hash mismatch reports the
actual fingerprint; review lock/dependency changes before updating it. The
remaining commands run offline with the pinned venv mounted. Write retained
artifacts under `/out`; other temporary writes are not the target's output.
See the [complete example](./../../../example/hello-python/build.want).

## Choose the command or interpreter

With the configured `ready` context:

```spore
res = (python.python ready src ["-m", "unittest", "discover"])
_ = (python.checkExit (res 0))
((res 1) 1)
```

`python.python` prefixes the interpreter; `python.uv` prefixes uv;
`python.cmd` accepts a full argv on PATH, and `python.sh` runs a shell script.
Always check their exit codes. Use `python.withEnv` for environment entries.
`PYTHON_3_13` selects that pinned interpreter series; explicit versions and
`UV_LATEST`/`PYTHON_LATEST` are in [dist.sp](./dist.sp). `uvDist` and `pythonDist`
return toolchain filesystems when constructing a custom environment.
