"""几个大文件拆成了多个小文件，清单在 source_parts.json，按原来的先后顺序排。

检查里按原文件名读，read_source 会把拆开的各部分按顺序接起来。
这样「应该有某段」和「不该有某段」两种检查都覆盖到全部内容，不会因为代码搬走而假通过。
以后再从这几个文件里拆出新文件，把文件名加进清单。
"""
import json
import pathlib

PARTS = json.loads((pathlib.Path(__file__).resolve().parent / "source_parts.json").read_text(encoding="utf-8"))


def read_source(path):
    path = pathlib.Path(path)
    names = PARTS.get(path.name, [path.name])
    return "\n".join((path.parent / name).read_text(encoding="utf-8") for name in names)
