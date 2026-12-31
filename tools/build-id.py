#!/usr/bin/env python3
"""One UTC build number per source revision, shared by Pages and Mac releases."""
import os
from pathlib import Path
import subprocess
import time

root = Path(__file__).resolve().parents[1]
if (root / '.git').exists():
    # Use the committer date, not the clock on two independent CI runners.
    epoch = int(subprocess.check_output(['git', 'log', '-1', '--format=%ct'], cwd=root))
else:
    # Source archives have no Git metadata. Don't pick up a parent checkout.
    epoch = int(os.environ.get('SOURCE_DATE_EPOCH', time.time()))
print(time.strftime('%Y%m%d%H%M', time.gmtime(epoch)))
