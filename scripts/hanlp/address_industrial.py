#!/usr/bin/env python3
"""Frozen synthetic industrial address stress cases, without identifying data."""
from hashlib import sha256
from pathlib import Path
import json

OUTPUT = Path(__file__).resolve().parents[2] / ".build/hanlp/v107/industrial-holdout.json"
SHA256 = "2f45b095f64a175744fa3ed8ff546081623d8e88615211ac5b87d8136ab88f4f"

# Independent fictional locations. Vertical bars denote OCR line breaks.
CASES = [
    "明川镇芦塘二村|丰海工业区5号厂房（三楼）锦澄基地16号",
    "栖沙镇双榕村联宇工业园A栋厂房|（2层）青杨园区72号",
    "茂竹乡新浦五村海平工业区|第三幢厂房（一楼）|岚港基地9号",
    "瑞丰镇莲汀村光昇工业园2号厂房（二层）|新潮园区31号",
    "桐石镇北岗一村益华工业区B座厂房（四楼）春林基地|28号",
    "青湾乡溪尾村|德旺工业园6栋厂房(3楼)|林源园区55号",
    "锦田镇石滩七村鸿佳工业区8号厂房（2|楼）杉港基地17号",
    "向浦镇港东村永临工业园|厂房3栋（一层）华尚园区6号",
    "木樟镇西荷三村|安博工业区1号厂房（五层）静浦基地4|3号",
    "清畔镇新柳村海成工业园C栋厂房（二楼）恒泽园|区80号",
    "柏塘乡大河九村祺兴工业区四号厂|房（3层）|星泰基地12号",
    "东桦镇小岭村隆新工业园7幢厂房（首层）|景晖园区25号",
    "南岑镇高塘四村|耀晟工业区2号厂房（一楼）明桐基|地67号",
    "松庭镇红桥村润祥工业园5号厂房|（4楼）鼎和基地103号",
    "竹阳镇古槐六村北新工业区|D栋厂房（二层）翔安园区|19号",
    "梅江乡平堤村兴泽工业园1号厂房(二楼)|裕昌基地38号",
]


def main():
    rows = [value.replace("|", "\n") for value in CASES]
    continuous = {text.replace("\n", "") for text in rows}
    assert len(continuous) == len(rows) == 16
    assert all(1 <= text.count("\n") <= 2 and all(text.split("\n")) for text in rows)
    assert all(len(text) <= 39 and text.endswith("号") for text in continuous)
    payload = (json.dumps(rows, ensure_ascii=False, indent=2) + "\n").encode()
    digest = sha256(payload).hexdigest()
    if digest != SHA256:
        raise ValueError(f"Industrial address checksum mismatch {digest}")
    OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    OUTPUT.write_bytes(payload)
    print(f"{len(rows)} samples, max length {max(map(len, continuous))}, sha256={digest}")


if __name__ == "__main__":
    main()
