#!/usr/bin/env python3
"""把 IPA 传到 iPhone 上全能签的「无线传输」（自改，见 docs/handoff.md「传到手机上的全能签」）。

用法：python3 scripts/send_ipa_wifi.py http://<手机上显示的地址>:8080 <IPA 路径>

走的是全能签网页版自己的上传流程：POST /api/upload/init → 按 2MB 分块 POST /api/upload/chunk → POST /api/upload/complete。
传完出现在全能签的「下载」（UserDownloads）里。只用 Python 标准库。
"""
import json, os, sys, uuid, urllib.request

if len(sys.argv) != 3:
    sys.exit(__doc__)
base, path = sys.argv[1].rstrip("/"), sys.argv[2]
name, total = os.path.basename(path), os.path.getsize(path)


def post_json(url, body):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


init = post_json(base + "/api/upload/init", {"fileName": name, "totalSize": total, "fresh": True})
if not init.get("ok"):
    sys.exit("init 失败: %r" % init)
uid = init["uploadId"]
offset = init.get("offset", 0) or 0
chunk = init.get("chunkSize") or 2 * 1024 * 1024
print("上传 %s（%d 字节）" % (name, total), flush=True)

with open(path, "rb") as f:
    while offset < total:
        end = min(offset + chunk, total) - 1          # end 含在内（和网页版一致）
        f.seek(offset)
        data = f.read(end - offset + 1)
        b = "----dd" + uuid.uuid4().hex
        parts = []
        for k, v in (("uploadId", uid), ("start", offset), ("end", end), ("total", total)):
            parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="chunk"; filename="chunk.part"\r\n'
                     f'Content-Type: application/octet-stream\r\n\r\n'.encode() + data + b"\r\n")
        parts.append(f"--{b}--\r\n".encode())
        body = b"".join(parts)
        q = f"uploadId={uid}&start={offset}&end={end}&total={total}"
        for attempt in range(3):                        # 网络抖动重试 3 次
            try:
                req = urllib.request.Request(base + "/api/upload/chunk?" + q, data=body, method="POST",
                                             headers={"Content-Type": "multipart/form-data; boundary=" + b})
                with urllib.request.urlopen(req, timeout=180) as r:
                    j = json.load(r)
                if j.get("ok"):
                    break
                err = j
            except Exception as e:
                err = e
        else:
            sys.exit("分块上传失败 @%d: %r" % (offset, err))
        offset = j["receivedBytes"] if isinstance(j.get("receivedBytes"), int) else end + 1
        print("\r%3d%%" % (offset * 100 // total), end="", flush=True)

print()
done = post_json(base + "/api/upload/complete", {"uploadId": uid})
print("完成:", json.dumps(done, ensure_ascii=False))
sys.exit(0 if done.get("ok") else 1)
