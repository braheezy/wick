"""Extract the Buildx Cobra tree and Bake target inventory from one verified archive."""
import re
import tarfile

from inventory import extract
from pins import version


def snapshot(archive):
    rows = extract(archive, False, buildx=True)
    with tarfile.open(archive) as source:
        go = source.extractfile(f"buildx-{version('buildx')}/bake/bake.go").read().decode()
    body = go.split("type Target struct {", 1)[1].split("\n}", 1)[0]
    keys = set(re.findall(r'hcl:"([\w-]+),optional"', body))
    # Target.GetEvalContexts and GetName handle matrix and name outside the struct.
    if not keys or not all(f'Name: "{k}"' in go for k in ("matrix", "name")):
        raise ValueError("Review Buildx Bake target schema")
    return dict(version=version("buildx"), commands=rows, targets=sorted(keys | {"matrix", "name"}))
