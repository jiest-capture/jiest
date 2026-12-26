#!/usr/bin/env python3
"""Download pinned upstream inputs, export MSRA NER, and verify the two CPU graphs."""

import argparse
import hashlib
import json
import logging
import os
import shutil
import subprocess
import tempfile
from itertools import accumulate
from pathlib import Path
from zipfile import ZipFile

os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"

import jieba
import numpy as np
import onnx
import onnxruntime as ort
import torch
from hanlp.common.transform import NormalizeCharacter
from hanlp.components.ner.transformer_ner import TransformerNamedEntityRecognizer
from hanlp.metrics.chunking.sequence_labeling import get_entities
from hanlp.transform.transformer_tokenizer import TransformerSequenceTokenizer
from onnxruntime.quantization import QuantType, quantize_dynamic
from transformers import ElectraTokenizerFast

ROOT = Path(__file__).resolve().parents[2] / ".build" / "hanlp"
MODELS = ROOT / "models"
MSRA = "msra_ner_electra_small_20220215_205503"
TABLE = "char_table_20210602_202632.json"
HFL = ("https://huggingface.co/hfl/chinese-electra-180g-small-discriminator/resolve/"
       "826a243f3f387450ef8d70de9c3d0706d8d8e924/")
ARTIFACTS = {
    "msra.zip": (f"https://file.hankcs.com/hanlp/ner/{MSRA}.zip",
                 "12d5222a0fe882c9651cecef3842c981464d541c214b6ccbaeaaa44861dcab3b"),
    "char_table.zip": (f"https://file.hankcs.com/hanlp/utils/{TABLE}.zip",
                       "1576a870ee9e43056485677edf82f615e68df66fb1afc6f06964cd6ac35f52d6"),
    "hfl/vocab.txt": (HFL + "vocab.txt", "45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c"),
    "hfl/config.json": (HFL + "config.json", "baca81bc1b187003480015d15215c1a37c306bdf10faf00f53ac99c4de437562"),
    "hfl/tokenizer_config.json": (HFL + "tokenizer_config.json",
                                  "61785aeaba176fba6d6489f27dccfd2ddee6aee2af0e590451cab7d8b57e0874"),
}
DICTIONARY = Path(jieba.__file__).parent / "dict.txt"
DICTIONARY_SHA = "7197c3211ddd98962b036cdf40324d1ea2bfaa12bd028e68faa70111a88e12a8"
torch.set_num_threads(2)
jieba.setLogLevel(logging.WARNING)


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def prepare(offline):
    for name, (url, expected) in ARTIFACTS.items():
        path = ROOT / name
        if not path.exists() and not offline:
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.with_suffix(".part")
            subprocess.run(["curl", "--proto", "=https", "-fsSL", "--retry", "3",
                            "-o", str(tmp), url], check=True)
            if digest(tmp) != expected:
                raise ValueError(f"Unexpected download SHA-256 for {name}")
            tmp.replace(path)
        if digest(path) != expected:
            raise ValueError(f"Unexpected SHA-256 for {name}")
    if digest(DICTIONARY) != DICTIONARY_SHA:
        raise ValueError("Unexpected jieba dictionary SHA-256")
    for archive_name, members in [
        ("msra.zip", [f"{MSRA}/{f}" for f in ("config.json", "vocabs.json", "model.pt")]),
        ("char_table.zip", [TABLE]),
    ]:
        with ZipFile(ROOT / archive_name) as archive:
            for member in members:
                path = ROOT / member
                if path.exists():
                    with archive.open(member) as stream:
                        if digest(path) == hashlib.file_digest(stream, "sha256").hexdigest():
                            continue
                archive.extract(member, ROOT)


def original(offline=True):
    prepare(offline)
    recognizer = TransformerNamedEntityRecognizer()
    recognizer.load(str(ROOT / MSRA), transformer=str(ROOT / "hfl"), devices=-1, verbose=False,
                    transform=NormalizeCharacter(str(ROOT / TABLE), "token", "token"))
    # HanLP accepts partial checkpoints by default. Check every trained tensor explicitly.
    params = torch.load(ROOT / MSRA / "model.pt", map_location="cpu", weights_only=True)
    trained = dict(recognizer.model.named_parameters())
    if trained.keys() != params.keys() or not all(torch.equal(v, params[k]) for k, v in trained.items()):
        raise ValueError("Incomplete or incompatible HanLP state")
    return recognizer


class ExportGraph(torch.nn.Module):
    """Keep HanLP's learned modules. Remove data-dependent Python branches from pooling."""

    def __init__(self, recognizer):
        super().__init__()
        model = recognizer.model
        if model.crf is not None or not model.encoder.average_subwords:
            raise ValueError("Unexpected HanLP architecture")
        self.electra = model.encoder.transformer
        self.relative = model.secondary_encoder
        self.classifier = model.classifier

    def forward(self, input_ids, token_span):
        states = self.electra(input_ids, attention_mask=input_ids.ne(0))[0]
        valid = token_span.ne(0)
        indices = token_span.flatten(1).unsqueeze(-1).expand(-1, -1, states.size(-1))
        pieces = states.gather(1, indices).reshape(*token_span.shape, states.size(-1))
        summed = (pieces * valid.unsqueeze(-1)).sum(dim=2)
        words = summed / valid.sum(dim=2, keepdim=True).clamp_min(1)
        return self.classifier(self.relative(words, mask=valid.any(dim=2)))


def encode(transform, tokenize, words):
    sample = tokenize(transform({"token": words}))
    spans = sample["token_token_span"]
    padded = np.zeros((1, len(words), max(map(len, spans))), dtype=np.int64)
    for i, span in enumerate(spans):
        padded[0, i, :len(span)] = span
    return {"input_ids": np.array([sample["token_input_ids"]], dtype=np.int64), "token_span": padded}


def export(recognizer, output):
    fp32 = output / "fp32" / "model.onnx"
    int8 = output / "int8" / "model.onnx"
    for path in (fp32, int8):
        path.parent.mkdir(parents=True, exist_ok=True)
    sample = encode(recognizer.config.transform, recognizer.tokenizer_transform,
                    ["王小明", "就职于", "北京", "大学", "。"])
    inputs = tuple(torch.from_numpy(a) for a in sample.values())
    torch.onnx.export(ExportGraph(recognizer).eval(), inputs, fp32, opset_version=17, dynamo=False,
                      input_names=["input_ids", "token_span"], output_names=["logits"],
                      dynamic_axes={"input_ids": {0: "batch", 1: "pieces"},
                                    "token_span": {0: "batch", 1: "words", 2: "width"},
                                    "logits": {0: "batch", 1: "words"}})
    quantize_dynamic(str(fp32), str(int8), op_types_to_quantize=["MatMul"],
                     per_channel=True, weight_type=QuantType.QInt8)
    config = {"labels": recognizer.vocabs.tag.idx_to_token, "normalize": json.loads((ROOT / TABLE).read_text())}
    for path in (fp32, int8):
        onnx.checker.check_model(str(path), full_check=True)
        folder = path.parent
        shutil.copyfile(ROOT / "hfl" / "vocab.txt", folder / "vocab.txt")
        shutil.copyfile(DICTIONARY, folder / "jieba.txt")
        (folder / "config.json").write_text(json.dumps(config, ensure_ascii=False, sort_keys=True) + "\n")
        sums = {name: digest(folder / name) for name in ["model.onnx", "config.json", "vocab.txt", "jieba.txt"]}
        (folder / "sha256.json").write_text(json.dumps(sums, indent=2) + "\n")
        sums["sha256.json"] = digest(folder / "sha256.json")
        (folder / "SHA256SUMS").write_text("".join(f"{sha}  {name}\n" for name, sha in sums.items()))
        print(folder.name, path.stat().st_size, sums["model.onnx"])


def session(folder):
    pinned = Path(__file__).with_name(f"convert-{folder.name}.sha256").read_text()
    if (folder / "SHA256SUMS").read_text() != pinned:
        raise ValueError(f"{folder.name} manifest differs from the pinned build")
    for line in pinned.splitlines():
        expected, name = line.split()
        if digest(folder / name) != expected:
            raise ValueError(f"Unexpected {folder.name} SHA-256 for {name}")
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    return ort.InferenceSession(str(folder / "model.onnx"), options, providers=["CPUExecutionProvider"])


def load_predictor(kind, *, models=MODELS, recognizer=None):
    """Offline test API. Return (raw HanLP label, start, exclusive end) in Unicode code points."""
    if kind == "original":
        if recognizer is None:
            recognizer = original()

        def infer(words):
            return [(label, a, b) for _, label, a, b in recognizer(words)]
    elif kind in {"fp32", "int8"}:
        folder = models / kind
        runtime = session(folder)
        config = json.loads((folder / "config.json").read_text())
        transform = NormalizeCharacter(config["normalize"], "token", "token")
        tokenize = TransformerSequenceTokenizer(ElectraTokenizerFast(vocab_file=str(folder / "vocab.txt")),
                                                "token", ret_token_span=True)

        def infer(words):
            logits = runtime.run(["logits"], encode(transform, tokenize, words))[0][0]
            return get_entities([config["labels"][i] for i in logits.argmax(axis=-1)])
    else:
        raise ValueError("Expected original, fp32 or int8")

    @torch.inference_mode()
    def predict(texts):
        predictions = []
        for text in texts:
            entities = []
            # Keep each graph call inside the 512-position ELECTRA limit, including CLS and SEP.
            for offset in range(0, len(text), 510):
                words = jieba.lcut(text[offset:offset + 510], HMM=True)
                bounds = list(accumulate(map(len, words), initial=offset))
                entities.extend((label, bounds[a], bounds[b]) for label, a, b in infer(words))
            predictions.append(entities)
        return predictions

    return predict


@torch.inference_mode()
def verify(recognizer, models):
    cases = [["好"], ["王小明", "在", "北京", "大学", "工作", "。"],
             ["😀", "联系人", "：", " ", "王小明", "\r\n", "浙江省", "杭州市", "西湖区", "文三路", "19", "号"],
             ["A1fFL2828", " ", "xyz", "　", "１", "２", "３", "Ａ", "Ｂ", "Ｃ", "😀", "\t", "\n", "foo", ".", "com"],
             ["中"] * 510]
    for kind in ("fp32", "int8"):
        runtime = session(models / kind)
        equal = total = 0
        peak = 0.0
        for words in cases:
            feed = encode(recognizer.config.transform, recognizer.tokenizer_transform, words)
            expected, _ = recognizer.model(torch.tensor([len(words)]), **{
                k: torch.from_numpy(v) for k, v in feed.items()})
            expected = expected.numpy()
            actual = runtime.run(["logits"], feed)[0]
            if actual.shape != expected.shape or not np.isfinite(actual).all():
                raise ValueError(f"{kind} produced invalid logits")
            peak = max(peak, float(np.max(np.abs(actual - expected))))
            equal += int(np.sum(actual.argmax(-1) == expected.argmax(-1)))
            total += len(words)
            if kind == "fp32":
                np.testing.assert_allclose(actual, expected, rtol=1e-4, atol=2e-4)
        print(f"{kind} matched tags {equal}/{total}, max |Δlogit| {peak:.7g}")
        verify_batch(recognizer, runtime, kind, cases[:3])
    texts = ["😀联系人： 王小明\r\n浙江省杭州市西湖区文三路19号", "王小明在北京大学工作。", "a", ""]
    baseline = load_predictor("original", recognizer=recognizer)(texts)
    if baseline != load_predictor("fp32", models=models)(texts):
        raise ValueError("FP32 entity mismatch")
    quantized = load_predictor("int8", models=models)(texts)
    print(f"INT8 exact decoded samples {sum(x == y for x, y in zip(baseline, quantized))}/{len(texts)}")


def verify_batch(recognizer, runtime, kind, cases):
    items = [encode(recognizer.config.transform, recognizer.tokenizer_transform, words) for words in cases]
    feed = {}
    for name in ("input_ids", "token_span"):
        lengths = np.max([item[name].shape for item in items], axis=0)
        feed[name] = np.concatenate([np.pad(item[name], [(0, pad) for pad in lengths - item[name].shape])
                                     for item in items])
    lens = torch.tensor(list(map(len, cases)))
    expected, mask = recognizer.model(lens, **{k: torch.from_numpy(v) for k, v in feed.items()})
    actual = runtime.run(["logits"], feed)[0]
    if actual.shape != tuple(expected.shape) or not np.isfinite(actual).all():
        raise ValueError(f"{kind} returned invalid padded batch")
    delta = np.abs(actual[mask.numpy()] - expected[mask].numpy())
    if kind == "fp32":
        np.testing.assert_allclose(actual[mask.numpy()], expected[mask].numpy(), rtol=1e-4, atol=2e-4)
    print(f"{kind} padded batch {len(items)}, max |Δlogit| {delta.max():.7g}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true", help="Require cached source files")
    parser.add_argument("--verify-only", action="store_true", help="Compare existing graphs without downloading")
    args = parser.parse_args()
    recognizer = original(offline=args.offline or args.verify_only)
    if args.verify_only:
        verify(recognizer, MODELS)
        return
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        output = Path(temp)
        export(recognizer, output)
        verify(recognizer, output)
        for kind in ("fp32", "int8"):
            destination = MODELS / kind
            destination.mkdir(exist_ok=True, parents=True)
            for artifact in (output / kind).iterdir():
                artifact.replace(destination / artifact.name)


if __name__ == "__main__":
    main()
