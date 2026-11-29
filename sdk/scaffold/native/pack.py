"""Entry point the CLI runs for every action. Do not edit; edit lang/."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True

import lang  # noqa: E402
from wasdon_pack import main  # noqa: E402

main(lang)
