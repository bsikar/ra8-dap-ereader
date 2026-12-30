#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

CLI entry point delegating to `examples/hello_fwapp/pack_fwapp.py`.
"""

from __future__ import annotations

import sys
from pathlib import Path

_IMPL_DIR = Path(__file__).resolve().parent.parent / "examples" / "hello_fwapp"
if str(_IMPL_DIR) not in sys.path:
    sys.path.insert(0, str(_IMPL_DIR))

from pack_fwapp import main  # noqa: E402

if __name__ == "__main__":
    raise SystemExit(main())
