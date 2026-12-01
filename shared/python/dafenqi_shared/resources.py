"""Per-tool data roots and shared logging defaults for desktop scripts."""

import logging
import os
from pathlib import Path


def support_root(name, override):
    return Path(os.environ.get(override, str(Path.home() / "Library/Application Support" / name)))


def model_root(root):
    return root / "models"


def initialize_log(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    logging.basicConfig(filename=path, level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
