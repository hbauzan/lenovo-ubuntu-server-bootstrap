# Python 3.14 and diagnostics (`fandango3`)

- Runtime: CPython **3.14.4** in `/opt/murray-kb-venv`. Prefer the stdlib. Do not `pip install` on the host at runtime.
- Offline engineering KB: `python-bundle.sqlite` (`bundle_id: python-core`) with combinable scopes `python-stdlib` and `python-sysadmin`. Sync with `murray-kb-sync --with-python` after a `python-vYYYY.MM.DD` GitHub Release. Combined `*.sqlite` under `/srv/ai-kb/db` must stay under the 20 GiB cap.
- Query: `murray-ask -c python-stdlib` for library docs (`subprocess`, `sqlite3`, `http.client`, `socket`, `pathlib`); add `python-sysadmin` for venv, packaging, and interpreter usage.
- Process execution: `subprocess.run([...], shell=False, timeout=..., check=...)`. Never pass untrusted strings through a shell.
- Persistence: write SQLite/JSON via a temp file in the same directory, `fsync`, then `os.replace` (atomic swap). Keep secrets out of the KB, argv, and logs.
- Diagnostics: live host state is out of this KB. Use curated runbooks plus `-c fandango3,status` until the read-only diagnostic collector is installed. Do not wake `murray-llm` just to inspect the machine.
