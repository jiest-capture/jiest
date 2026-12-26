#!/usr/bin/env python3
"""Independent synthetic multiline industrial delivery addresses."""
from hashlib import sha256
from pathlib import Path
import json

OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v107/industrial-final.json"
SHA256 = "f21e49db156e2c0ea1a018acdd3b220cf72529f39a65c65777c14bcefc8651a4"
CASES = [
    "鹤泽镇白柳村三组\n东林制造基地兴源路26号2栋厂房",
    "安岚乡榆湾村第六组星河生产基地\n39号厂房（二楼）",
    "新桥镇塘西村四组\n云泉工业基地南门18号\n五号厂房一层",
    "岚石镇上溪村二组同昌路57号\n瑞达加工基地A栋厂房",
    "青桐镇岭北村七组\n金茂产业基地12号厂房（三层）",
    "柳原乡双堤村八组\n启元生产基地振兴街64号\n3幢厂房",
    "石溪镇长坡村一组南苑工业基地\n松岭路29号厂房西侧",
    "溪亭镇东坪村五组西港路101号\n丰达制造基地\n四号厂房二层",
    "玉溪乡新岭村九组\n正禾加工基地8号厂房北门",
    "莲湖镇桥南村十组凌丰产业基地\n创业路47号B座厂房",
    "临松镇河岸村二组\n锦峰工业基地6号厂房\n一楼收货区",
    "凤池镇云台村三组宏盛路72号\n晋元生产基地1栋厂房",
]


def main():
    continuous = {address.replace("\n", "") for address in CASES}
    assert len(continuous) == len(CASES) == 12
    assert all(1 <= value.count("\n") <= 2 and min(map(len, value.splitlines())) >= 4 for value in CASES)
    assert all(len(value) <= 39 and all(word in value for word in ("村", "组", "基地", "号", "厂房"))
               for value in continuous)
    payload = (json.dumps(CASES, ensure_ascii=False, indent=2) + "\n").encode()
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Unexpected industrial final checksum {digest}")
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_bytes(payload)
    print(f"{len(CASES)} records, maximum {max(map(len, continuous))} characters, sha256={digest}")


if __name__ == "__main__":
    main()
