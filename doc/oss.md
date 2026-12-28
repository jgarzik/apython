# External pure-Python projects

Measured 2026-12-28 under an apython venv (`./apython -m venv`), with
pytest 9.2.0, against the sdist test suites:

- click 8.5.1: all tests pass.
- attrs 26.1.0: all tests pass (hypothesis pinned to 6.98.0; 6.100+
  imports a C extension).
- requests 2.34.2: all tests that do not need the `httpbin` fixture
  pass. The fixture needs `pytest-httpbin`, whose `cffi` backend is a
  C extension, so those tests error before running.

Installs are `pip install` into the venv, which works because
`ensurepip` ships with the venv.
