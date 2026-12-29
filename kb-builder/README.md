# kb-builder — offline manuals harvester and Hybrid SQLite builder

Builds `manuals-bundle.sqlite` with FTS5 BM25 (`unicode61 remove_diacritics 2`) and `sqlite-vec` embeddings from `intfloat/multilingual-e5-small` (`onnx/model_O4.onnx`, 384 dims) via ONNX Runtime CPU.

## Local build

```bash
python3 -m venv /tmp/murray-kb-venv
/tmp/murray-kb-venv/bin/pip install -r kb-builder/requirements.txt
/tmp/murray-kb-venv/bin/python kb-builder/harvest_manuals.py
/tmp/murray-kb-venv/bin/python kb-builder/build_index.py
/tmp/murray-kb-venv/bin/python kb-builder/verify_bundle.py
/tmp/murray-kb-venv/bin/python kb-builder/write_lock.py \
  --manifest kb-builder/.cache/out/manifest.json \
  --harvest-meta kb-builder/.cache/harvest/harvest-meta.json \
  --zst kb-builder/.cache/out/manuals-bundle.sqlite.zst \
  --sha256sums kb-builder/.cache/out/SHA256SUMS
```

Release manifest path is always `manifest.json` next to the SQLite bundle. Local-state builds write `local-state.manifest.json`.

Never commit `.sqlite`, `.sqlite.zst`, `.gguf`, ONNX caches, or raw harvested manuals. Publish the compressed bundle through GitHub Releases.

Hard cap: uncompressed harvest + SQLite must stay under 20 GiB.
