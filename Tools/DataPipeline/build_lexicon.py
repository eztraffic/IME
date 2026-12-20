#!/usr/bin/env python3
"""
Tools/DataPipeline/build_lexicon.py
Builds the HaoZhuyin production binary lexicon (Magic: ZYLX, Version: 2).

Data sources (all cached under Tools/DataPipeline/cache/, gitignored):
- Vocabulary & base counts (MIT): OpenVanilla McBopomofo
    BPMFMappings.txt, BPMFBase.txt, phrase.occ, exclusion.txt, heterophony1/2/3.list
- Traditional Chinese training corpora (for statistical Bigram/Trigram + Kneser-Ney smoothing):
    * Delta Reading Comprehension Dataset (DRCD, CC BY-SA 3.0) — train + dev splits (~4.59M chars)
    * Universal Dependencies UD_Chinese-GSD (CC BY-SA 4.0) — train + dev splits (~111k tokens)
    * Optional user-supplied corpora via --corpus PATH (file or directory of .txt files)
- Strictly held-out evaluation sets (never used for training):
    * DRCD_test.json
    * zh_gsd-ud-test.conllu

Binary format: ZYLX v2 (little-endian)
- Header (36 bytes):
    magic: 4s ("ZYLX")
    version: u16 (2)
    flags: u16 (0)
    stringCount: u32
    syllableCount: u32
    entryCount: u32
    bigramCount: u32
    triContextCount: u32
    trigramCount: u32
    backoffCount: u32
- Section 1: String Table (stringCount items: u16 byteLen + UTF-8 bytes)
- Section 2: Syllable Table (syllableCount items: u8 byteLen + UTF-8 bytes)
- Section 3: Entries (entryCount items: u32 wordId, f32 cost, u8 sylCount, u16[sylCount] sylIds)
- Section 4: CSR Bigrams (rowOffsets[stringCount+1], nextIds[bigramCount], costs[bigramCount])
- Section 5: CSR Trigrams (ctxKeys[triContextCount], rowOffsets[triContextCount+1], nextIds[trigramCount], costs[trigramCount])
- Section 6: Backoff Weights (f32[stringCount], -1.0 means absent/default)
"""

import argparse
import json
import math
import os
import re
import struct
import time
import urllib.request
from collections import Counter, defaultdict

MCBOPOMOFO_BASE_URL = "https://raw.githubusercontent.com/openvanilla/McBopomofo/master/Source/Data/"
REMOTE_FILES = {
    "BPMFMappings.txt": MCBOPOMOFO_BASE_URL + "BPMFMappings.txt",
    "phrase.occ": MCBOPOMOFO_BASE_URL + "phrase.occ",
    "BPMFBase.txt": MCBOPOMOFO_BASE_URL + "BPMFBase.txt",
    "exclusion.txt": MCBOPOMOFO_BASE_URL + "exclusion.txt",
    "heterophony1.list": MCBOPOMOFO_BASE_URL + "heterophony1.list",
    "heterophony2.list": MCBOPOMOFO_BASE_URL + "heterophony2.list",
    "heterophony3.list": MCBOPOMOFO_BASE_URL + "heterophony3.list",
}

CORPUS_FILES = {
    "DRCD_training.json": "https://raw.githubusercontent.com/DRCKnowledgeTeam/DRCD/master/DRCD_training.json",
    "DRCD_dev.json": "https://raw.githubusercontent.com/DRCKnowledgeTeam/DRCD/master/DRCD_dev.json",
    "DRCD_test.json": "https://raw.githubusercontent.com/DRCKnowledgeTeam/DRCD/master/DRCD_test.json",
    "zh_gsd-ud-train.conllu": "https://raw.githubusercontent.com/UniversalDependencies/UD_Chinese-GSD/master/zh_gsd-ud-train.conllu",
    "zh_gsd-ud-dev.conllu": "https://raw.githubusercontent.com/UniversalDependencies/UD_Chinese-GSD/master/zh_gsd-ud-dev.conllu",
    "zh_gsd-ud-test.conllu": "https://raw.githubusercontent.com/UniversalDependencies/UD_Chinese-GSD/master/zh_gsd-ud-test.conllu",
}

BOS = "<s>"
EOS = "</s>"
CJK_CLAUSE_RE = re.compile(r"[\u4e00-\u9fff]+")

PROJECT_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../.."))
CACHE_DIR = os.path.join(PROJECT_ROOT, "Tools", "DataPipeline", "cache")
OUTPUT_DIRS = [os.path.join(PROJECT_ROOT, "Sources", "ZhuyinEngine", "Resources")]

os.makedirs(CACHE_DIR, exist_ok=True)
for out_dir in OUTPUT_DIRS:
    os.makedirs(out_dir, exist_ok=True)


def is_valid_cached_file(path: str, min_bytes: int = 200) -> bool:
    if not os.path.exists(path) or os.path.getsize(path) < min_bytes:
        return False
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            head = f.read(512).strip().lower()
            if head.startswith("<!doctype html") or "<html" in head:
                return False
        return True
    except Exception:
        return False


def download_if_needed(url: str, filename: str) -> str:
    path = os.path.join(CACHE_DIR, filename)
    if is_valid_cached_file(path):
        print(f"Using cached {filename} ({os.path.getsize(path):,} bytes)")
        return path

    print(f"Downloading {url} -> {path}...")
    req = urllib.request.Request(
        url,
        headers={"User-Agent": "Mozilla/5.0 (compatible; HaoZhuyinLexiconBuilder/2.0)"},
    )
    with urllib.request.urlopen(req, timeout=60) as resp, open(path, "wb") as out_f:
        out_f.write(resp.read())

    if not is_valid_cached_file(path):
        raise ValueError(f"Downloaded file {path} from {url} is not valid")
    print(f"Downloaded {filename} ({os.path.getsize(path):,} bytes)")
    return path


def load_drcd_clauses(json_path: str) -> list[str]:
    clauses: list[str] = []
    with open(json_path, "r", encoding="utf-8") as f:
        obj = json.load(f)
    for article in obj.get("data", []):
        for para in article.get("paragraphs", []):
            ctx = para.get("context", "")
            for m in CJK_CLAUSE_RE.findall(ctx):
                if len(m) >= 2:
                    clauses.append(m)
            for qa in para.get("qas", []):
                q = qa.get("question", "")
                for m in CJK_CLAUSE_RE.findall(q):
                    if len(m) >= 2:
                        clauses.append(m)
    return clauses


def load_ud_clauses(conllu_path: str) -> list[str]:
    clauses: list[str] = []
    tokens: list[str] = []
    with open(conllu_path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                if tokens:
                    sentence = "".join(tokens)
                    for m in CJK_CLAUSE_RE.findall(sentence):
                        if len(m) >= 2:
                            clauses.append(m)
                    tokens = []
            elif not line.startswith("#"):
                parts = line.split("\t")
                if len(parts) >= 2 and "-" not in parts[0] and "." not in parts[0]:
                    tokens.append(parts[1])
    if tokens:
        sentence = "".join(tokens)
        for m in CJK_CLAUSE_RE.findall(sentence):
            if len(m) >= 2:
                clauses.append(m)
    return clauses


def load_extra_corpus_clauses(corpus_path: str) -> list[str]:
    clauses: list[str] = []
    paths: list[str] = []
    if os.path.isdir(corpus_path):
        for root, _, files in os.walk(corpus_path):
            for fn in sorted(files):
                if fn.endswith((".txt", ".md")):
                    paths.append(os.path.join(root, fn))
    elif os.path.isfile(corpus_path):
        paths.append(corpus_path)

    for p in paths:
        with open(p, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                for m in CJK_CLAUSE_RE.findall(line):
                    if len(m) >= 2:
                        clauses.append(m)
    return clauses


def segment_clause(
    clause: str,
    word_cost: dict[str, float],
    max_len: int = 6,
    oov_cost: float = 16.0,
    boundary_cost: float = 2.0,
) -> list[str]:
    """Fast DP unigram word segmenter aligned strictly with the engine vocabulary."""
    n = len(clause)
    if n == 0:
        return []
    dp = [1e18] * (n + 1)
    prev = [0] * (n + 1)
    dp[0] = 0.0
    for i in range(n):
        base = dp[i]
        limit = min(n, i + max_len)
        for j in range(i + 1, limit + 1):
            w = clause[i:j]
            wc = word_cost.get(w)
            if wc is None:
                if j == i + 1:
                    wc = oov_cost
                else:
                    continue
            # Boundary cost naturally prefers multi-character dictionary words (e.g. 道德經, 一部, 經典, 名作)
            cand = base + wc + boundary_cost
            if cand < dp[j]:
                dp[j] = cand
                prev[j] = i
    words: list[str] = []
    cur = n
    while cur > 0:
        p = prev[cur]
        words.append(clause[p:cur])
        cur = p
    words.reverse()
    return words


def main():
    parser = argparse.ArgumentParser(description="Build HaoZhuyin ZYLX v2 lexicon & statistical LM.")
    parser.add_argument("--corpus", type=str, default=None, help="Optional extra zh-TW .txt/.md corpus file or directory")
    parser.add_argument("--skip-corpus-download", action="store_true", help="Skip downloading DRCD/UD if unavailable")
    parser.add_argument("--min-bigram-count", type=int, default=2, help="Minimum corpus bigram count to retain")
    parser.add_argument("--min-trigram-count", type=int, default=2, help="Minimum corpus trigram count to retain")
    args = parser.parse_args()

    t0 = time.time()
    print("=== HaoZhuyin ZYLX v2 Lexicon & Statistical LM Builder ===")

    # 1. Download/verify McBopomofo base data
    local_files = {fn: download_if_needed(url, fn) for fn, url in REMOTE_FILES.items()}

    # 2. Download/verify Traditional Chinese corpora
    corpus_paths = {}
    if not args.skip_corpus_download:
        for fn, url in CORPUS_FILES.items():
            try:
                corpus_paths[fn] = download_if_needed(url, fn)
            except Exception as exc:
                print(f"Warning: failed to fetch {fn}: {exc}")

    # 3. Parse phrase occurrences & apply exclusion.txt
    print("Parsing phrase occurrences (phrase.occ)...")
    raw_occ: dict[str, int] = {}
    with open(local_files["phrase.occ"], "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) >= 2:
                try:
                    raw_occ[parts[0]] = int(parts[1])
                except ValueError:
                    pass

    occ = dict(raw_occ)
    excl: dict[str, list[str]] = defaultdict(list)
    with open(local_files["exclusion.txt"], "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) >= 2:
                excl[parts[0]].append(parts[1])
    for k, targets in excl.items():
        if k in occ:
            occ[k] = max(0, occ[k] - sum(occ.get(v, 0) for v in targets))

    # 4. Load heterophony priorities
    h1, h2, h3 = {}, {}, {}
    for fname, target_map in [
        ("heterophony1.list", h1),
        ("heterophony2.list", h2),
        ("heterophony3.list", h3),
    ]:
        with open(local_files[fname], "r", encoding="utf-8") as f:
            for line in f:
                parts = line.strip().split()
                if len(parts) >= 2:
                    target_map[parts[0]] = parts[1]

    excluded_readings = {
        ("復", "ㄈㄡˋ"),
        ("复", "ㄈㄡˋ"),
        ("文", "ㄨㄣˋ"),
    }

    # Curated frequency overrides aligned to raw occurrence scale (NO hardcoded cost constants)
    freq_overrides = {
        ("字", "ㄗˋ"): 45000.0,
        ("自", "ㄗˋ"): 40000.0,
        ("行", "ㄒㄧㄥˊ"): 60000.0,
        ("行", "ㄏㄤˊ"): 45000.0,
    }
    # Ensure neutral-tone variants share primary word frequency
    alias_tone_pairs = [
        ("的", "˙ㄉㄜ"), ("的", "ㄉㄜ˙"),
        ("了", "˙ㄌㄜ"), ("了", "ㄌㄜ˙"),
    ]

    # 5. Extract ALL attested multi-character phrases (occ > 0) from BPMFMappings.txt
    #    This removes the previous 45,000 cap and recovers ~59k valid phrases (e.g. 道德經).
    print("Parsing ALL attested phrases (occ > 0) from BPMFMappings.txt...")
    phrase_entries: dict[tuple[str, str], float] = {}
    vocab_best_occ: dict[str, float] = {}
    with open(local_files["BPMFMappings.txt"], "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            word = parts[0]
            zhuyin = " ".join(parts[1:])
            if (word, zhuyin) in excluded_readings:
                continue
            freq = occ.get(word, 0)
            if freq <= 0:
                continue
            key = (word, zhuyin)
            if key not in phrase_entries or freq > phrase_entries[key]:
                phrase_entries[key] = float(freq)
            if word not in vocab_best_occ or freq > vocab_best_occ[word]:
                vocab_best_occ[word] = float(freq)

    # 5b. Add citation-tone aliases for multi-character phrases with sandhi 一 (ㄧˊ/ㄧˋ -> ㄧ)
    #     and 不 (ㄅㄨˊ -> ㄅㄨˋ), since Taiwan Zhuyin users frequently type citation tones
    #     (e.g. 進一步 as ㄐㄧㄣˋ ㄧ ㄅㄨˋ, 一字不漏 as ㄧ ㄗˋ ㄅㄨˋ ㄌㄡˋ).
    sandhi_aliases = 0
    for (word, zhuyin), freq in list(phrase_entries.items()):
        if len(word) < 2 or ("一" not in word and "不" not in word):
            continue
        syls = zhuyin.split()
        if len(syls) != len(word):
            continue
        changed = False
        alt_syls = list(syls)
        for idx, ch in enumerate(word):
            if ch == "一" and alt_syls[idx] in ("ㄧˊ", "ㄧˋ"):
                alt_syls[idx] = "ㄧ"
                changed = True
            elif ch == "不" and alt_syls[idx] == "ㄅㄨˊ":
                alt_syls[idx] = "ㄅㄨˋ"
                changed = True
        if changed:
            alt_key = (word, " ".join(alt_syls))
            if alt_key not in phrase_entries:
                phrase_entries[alt_key] = freq
                sandhi_aliases += 1
    print(f"Added {sandhi_aliases:,} citation-tone sandhi aliases for 一/不 multi-char phrases")

    # 6. Extract single characters from BPMFBase.txt
    print("Parsing single characters from BPMFBase.txt...")
    char_entries: dict[tuple[str, str], float] = {}
    big5_or_active: set[tuple[str, str]] = set()
    with open(local_files["BPMFBase.txt"], "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            char = parts[0]
            zhuyin = parts[1]
            src = parts[4] if len(parts) >= 5 else ""
            if zhuyin in {"˙", "ˇ", "ˋ", "ˊ"}:
                continue
            if (char, zhuyin) in excluded_readings:
                continue
            base_freq = float(occ.get(char, 0))
            if "big5" in src or base_freq > 0:
                big5_or_active.add((char, zhuyin))
            if char in h1:
                if zhuyin == h1[char]:
                    cf = base_freq
                elif char in h2 and zhuyin == h2[char]:
                    cf = base_freq * 0.5
                elif char in h3 and zhuyin == h3[char]:
                    cf = base_freq * 0.25
                else:
                    cf = max(0.5, base_freq * 0.05)
            else:
                cf = base_freq
            key = (char, zhuyin)
            if key not in char_entries or cf > char_entries[key]:
                char_entries[key] = cf
            if char not in vocab_best_occ or cf > vocab_best_occ[char]:
                vocab_best_occ[char] = cf

    # Ensure primary curated functional words are present with healthy counts
    for (w, z) in [("在", "ㄗㄞˋ"), ("再", "ㄗㄞˋ"), ("是", "ㄕˋ"), ("有", "ㄧㄡˇ"), ("的", "˙ㄉㄜ"), ("了", "˙ㄌㄜ")]:
        if (w, z) not in char_entries:
            char_entries[(w, z)] = float(raw_occ.get(w, 50000))
        big5_or_active.add((w, z))

    for (w, z) in alias_tone_pairs:
        char_entries[(w, z)] = max(char_entries.get((w, z), 0.0), float(raw_occ.get(w, 50000)))
        big5_or_active.add((w, z))

    for (w, z), f_val in freq_overrides.items():
        char_entries[(w, z)] = f_val
        big5_or_active.add((w, z))
        if f_val > vocab_best_occ.get(w, 0.0):
            vocab_best_occ[w] = f_val

    # Build word list for DP segmenter (from McBopomofo occ > 0)
    total_base_occ = sum(max(f, 0.5) for f in vocab_best_occ.values())
    seg_word_cost: dict[str, float] = {}
    for w, f in vocab_best_occ.items():
        if len(w) <= 6 and f > 0:
            seg_word_cost[w] = -math.log(max(f, 0.5) / total_base_occ)

    # 7. Load & segment training corpora (DRCD train+dev, UD train+dev, optional --corpus)
    train_clauses: list[str] = []
    if "DRCD_training.json" in corpus_paths:
        c = load_drcd_clauses(corpus_paths["DRCD_training.json"])
        print(f"Loaded DRCD_training: {len(c):,} clauses")
        train_clauses.extend(c)
    if "DRCD_dev.json" in corpus_paths:
        c = load_drcd_clauses(corpus_paths["DRCD_dev.json"])
        print(f"Loaded DRCD_dev: {len(c):,} clauses")
        train_clauses.extend(c)
    if "zh_gsd-ud-train.conllu" in corpus_paths:
        c = load_ud_clauses(corpus_paths["zh_gsd-ud-train.conllu"])
        print(f"Loaded UD_Chinese-GSD train: {len(c):,} clauses")
        train_clauses.extend(c)
    if "zh_gsd-ud-dev.conllu" in corpus_paths:
        c = load_ud_clauses(corpus_paths["zh_gsd-ud-dev.conllu"])
        print(f"Loaded UD_Chinese-GSD dev: {len(c):,} clauses")
        train_clauses.extend(c)
    if args.corpus:
        c = load_extra_corpus_clauses(args.corpus)
        print(f"Loaded extra corpus ({args.corpus}): {len(c):,} clauses")
        train_clauses.extend(c)

    print(f"Segmenting {len(train_clauses):,} training clauses for N-gram LM...")
    seg_t0 = time.time()
    unigram_cnt: Counter[str] = Counter()
    bigram_cnt: Counter[tuple[str, str]] = Counter()
    trigram_cnt: Counter[tuple[str, str, str]] = Counter()
    total_tokens = 0

    for clause in train_clauses:
        words = segment_clause(clause, seg_word_cost)
        if not words:
            continue
        total_tokens += len(words)
        unigram_cnt.update(words)
        # Count ONLY real word-to-word transitions (exclude synthetic BOS/EOS from comma-split clauses,
        # which otherwise bias short/isolated IME inputs toward comma-adjacent words like 巴/高/釋放).
        for i in range(len(words) - 1):
            bigram_cnt[(words[i], words[i + 1])] += 1
        for i in range(len(words) - 2):
            trigram_cnt[(words[i], words[i + 1], words[i + 2])] += 1

    print(
        f"Segmented in {time.time() - seg_t0:.2f}s: "
        f"{total_tokens:,} tokens, {len(unigram_cnt):,} unique words, "
        f"{len(bigram_cnt):,} raw bigrams, {len(trigram_cnt):,} raw trigrams"
    )

    # 8. Build final vocabulary entries (ALL occ > 0 phrases + all big5/active chars + top extended chars)
    sorted_phrases = sorted(phrase_entries.items(), key=lambda x: x[1], reverse=True)
    sorted_chars = sorted(char_entries.items(), key=lambda x: x[1], reverse=True)

    selected_entries: list[tuple[str, str, float]] = []
    seen_keys: set[tuple[str, str]] = set()
    for (w, z), freq in sorted_phrases:
        seen_keys.add((w, z))
        selected_entries.append((w, z, freq))

    target_extended_chars = 18000
    char_count = 0
    for (c, z), freq in sorted_chars:
        key = (c, z)
        if key in seen_keys:
            continue
        if key in big5_or_active or char_count < target_extended_chars:
            seen_keys.add(key)
            selected_entries.append((c, z, max(freq, 0.5)))
            char_count += 1

    print(
        f"Selected {len(selected_entries):,} entries "
        f"(Phrases: {len(sorted_phrases):,}, Chars: {char_count:,})"
    )

    # 9. Compute calibrated unigram probabilities (McBopomofo base + corpus continuation smoothing)
    #    Use a single consistent log-probability offset across unigrams, bigrams, and trigrams!
    n_bigram_types = max(1, len(bigram_cnt))
    cont_counts: Counter[str] = Counter()
    ctx_unique_next: Counter[str] = Counter()
    for (w1, w2), cnt in bigram_cnt.items():
        if cnt >= 1:
            cont_counts[w2] += 1
            ctx_unique_next[w1] += 1

    # Blend McBopomofo relative frequency (large coverage) with Kneser-Ney continuation prob (syntactic accuracy)
    word_max_freq: dict[str, float] = {}
    for w, z, freq in selected_entries:
        if freq > word_max_freq.get(w, 0.0):
            word_max_freq[w] = freq

    base_total = sum(max(f, 0.5) for f in word_max_freq.values()) + 1.0
    vocab_words = set(word_max_freq.keys()) | {BOS, EOS}

    # Blend McBopomofo relative frequency (large balanced coverage) with Kneser-Ney continuation prob
    p_unig: dict[str, float] = {}
    for w in vocab_words:
        if w in (BOS, EOS):
            p_unig[w] = 1e-7
            continue
        p_base = max(word_max_freq.get(w, 0.5), 0.5) / base_total
        p_cont = (cont_counts.get(w, 0) + 0.1) / (n_bigram_types + 0.1 * len(vocab_words))
        p_unig[w] = 0.85 * p_base + 0.15 * p_cont

    # True unshifted negative log-likelihood: Cost(w) = -ln(P(w)).
    # Shifting costs by a constant offset penalizes compounds relative to multi-token splits;
    # true unshifted -ln(P) keeps unigram, bigram, trigram, and backoff weights strictly consistent (>= 0).
    def prob_to_cost(p: float) -> float:
        return max(0.05, min(18.0, -math.log(max(p, 1e-10))))

    # Entry costs preserve heterophony ratios inside each word!
    final_entries: list[tuple[str, str, float]] = []
    for word, zhuyin, freq in selected_entries:
        w_max = max(word_max_freq.get(word, freq), 0.5)
        ratio = max(freq, 0.05) / w_max
        entry_p = p_unig[word] * ratio
        c = max(0.5, min(17.5, prob_to_cost(entry_p)))
        final_entries.append((word, zhuyin, round(c, 4)))

    # 10. Interpolated Kneser-Ney Bigram LM + per-word backoff weights alpha(w1) = -ln(lambda(w1))
    n1 = sum(1 for c in bigram_cnt.values() if c == 1)
    n2 = sum(1 for c in bigram_cnt.values() if c == 2)
    D2 = n1 / (n1 + 2.0 * n2) if (n1 + 2 * n2) > 0 else 0.75
    D2 = max(0.55, min(0.85, D2))
    print(f"Bigram KN discount D2 = {D2:.4f} (n1={n1:,}, n2={n2:,})")

    # Compute lambda(w1) and alpha(w1) with mild Dirichlet shrinkage (M=20) so tiny Wikipedia contexts
    # (e.g. a single article like 焦作市 -> 作|市) cannot dominate P(w2 | w1).
    shrink_m = 20.0
    lambda_map: dict[str, float] = {}
    backoff_weights: dict[str, float] = {}
    for w1, n_unique in ctx_unique_next.items():
        c1 = unigram_cnt.get(w1, 0)
        if c1 >= 2 and w1 in vocab_words:
            lam = (D2 * n_unique + shrink_m) / (c1 + shrink_m)
            lam = max(0.05, min(0.95, lam))
            lambda_map[w1] = lam
            backoff_weights[w1] = -math.log(lam)

    # Retain bigrams with count >= min_bigram_count (plus strong sentence boundary & confusion targets)
    min_bi = args.min_bigram_count
    confusion_words = {"在", "再", "的", "得", "地", "是", "事", "一部", "一步", "部", "步", "作", "做", "哪", "那", "因", "應", "已", "以", "月", "越"}
    final_bigrams: dict[tuple[str, str], float] = {}
    bigram_prob_lookup: dict[tuple[str, str], float] = {}

    for (w1, w2), cnt in bigram_cnt.items():
        if w1 not in vocab_words or w2 not in vocab_words:
            continue
        c1 = unigram_cnt.get(w1, 0)
        if c1 <= 0:
            continue
        lam = lambda_map.get(w1, 0.85)
        p_bi = max(cnt - D2, 0.0) / (c1 + shrink_m) + lam * p_unig[w2]
        keep = (cnt >= min_bi) or (cnt == 1 and w2 in confusion_words and c1 >= 5)
        if keep:
            final_bigrams[(w1, w2)] = prob_to_cost(p_bi)
            bigram_prob_lookup[(w1, w2)] = p_bi

    # Add light curated disambiguation guardrails ONLY where corpus lacked evidence (using same log-prob scale!)
    curated_prefer = [
        ("在", "任何"), ("在", "所有"), ("在", "每個"), ("在", "哪裡"), ("在", "那裡"),
        ("在", "這裡"), ("在", "學校"), ("在", "公司"), ("在", "台灣"), ("在", "家"),
        ("在", "進行"), ("在", "申請"),
        ("再", "次"), ("再", "一次"), ("再", "一回"), ("再", "度"), ("再", "見"),
        ("再", "說"), ("再", "試"), ("再", "確認"), ("再", "考慮"),
        ("覺", "得"), ("記", "得"), ("變", "得"), ("取", "得"), ("值", "得"),
        ("顯", "得"), ("獲", "得"), ("懂", "得"), ("認", "得"), ("捨", "得"),
        ("我", "的"), ("你", "的"), ("他", "的"), ("她", "的"), ("它", "的"),
        ("我們", "的"), ("你們", "的"), ("他們", "的"),
        ("是", "一部"), ("一部", "經典"), ("一部", "電影"), ("一部", "作品"), ("一部", "小說"),
    ]
    curated_discourage = [
        ("再", "任何"), ("再", "所有"), ("再", "每個"), ("再", "哪裡"), ("再", "那裡"),
        ("再", "這裡"), ("再", "學校"), ("再", "公司"), ("再", "台灣"),
        ("在", "次"), ("在", "一次"), ("在", "一回"), ("在", "度"), ("在", "見"),
        ("在", "確認"), ("在", "考慮"),
        ("覺", "的"), ("記", "的"), ("變", "的"), ("取", "的"), ("值", "的"),
        ("顯", "的"), ("獲", "的"), ("懂", "的"), ("認", "的"), ("捨", "的"),
        ("我", "得"), ("你", "得"), ("他", "得"), ("她", "得"), ("它", "得"),
    ]
    for w1, w2 in curated_prefer:
        if w1 in vocab_words and w2 in vocab_words:
            if (w1, w2) not in final_bigrams:
                bo_c = prob_to_cost(p_unig[w2]) + backoff_weights.get(w1, 1.0)
                final_bigrams[(w1, w2)] = max(0.5, bo_c - 1.5)
    for w1, w2 in curated_discourage:
        if w1 in vocab_words and w2 in vocab_words:
            # Ensure discouraged confusion pairs always pay a meaningful grammar penalty relative to backoff
            floor_penalty = prob_to_cost(p_unig[w2]) + 4.5
            cur_c = final_bigrams.get((w1, w2))
            if cur_c is None or cur_c < floor_penalty:
                final_bigrams[(w1, w2)] = floor_penalty

    print(f"Retained {len(final_bigrams):,} bigrams, {len(backoff_weights):,} backoff weights")

    # 11. Interpolated Trigram LM for Top-K Second-Pass Reranking
    tn1 = sum(1 for c in trigram_cnt.values() if c == 1)
    tn2 = sum(1 for c in trigram_cnt.values() if c == 2)
    D3 = tn1 / (tn1 + 2.0 * tn2) if (tn1 + 2 * tn2) > 0 else 0.75
    D3 = max(0.55, min(0.85, D3))

    tri_ctx_unique: Counter[tuple[str, str]] = Counter()
    tri_ctx_total: Counter[tuple[str, str]] = Counter()
    for (w0, w1, w2), cnt in trigram_cnt.items():
        tri_ctx_unique[(w0, w1)] += 1
        tri_ctx_total[(w0, w1)] += cnt

    min_tri = args.min_trigram_count
    final_trigrams: dict[tuple[str, str, str], float] = {}
    for (w0, w1, w2), cnt in trigram_cnt.items():
        if cnt < min_tri:
            continue
        if w0 not in vocab_words or w1 not in vocab_words or w2 not in vocab_words:
            continue
        c01 = tri_ctx_total[(w0, w1)]
        if c01 <= 0:
            continue
        lam3 = max(0.05, min(0.95, (D3 * tri_ctx_unique[(w0, w1)]) / c01))
        p_bi = bigram_prob_lookup.get((w1, w2))
        if p_bi is None:
            p_bi = lambda_map.get(w1, 0.85) * p_unig[w2]
        p_tri = max(cnt - D3, 0.0) / c01 + lam3 * p_bi
        final_trigrams[(w0, w1, w2)] = prob_to_cost(p_tri)

    print(f"Trigram KN discount D3 = {D3:.4f}; retained {len(final_trigrams):,} trigrams")

    # Sanity-print key pairs from our diagnostic sentence!
    print("\n--- Diagnostic LM Check ---")
    for w1, w2 in [("道德", "經"), ("是", "一部"), ("是", "一步"), ("一部", "經典"), ("一步", "經典"), ("經典", "名作"), ("經", "是"), ("經", "事"), ("在", "任何"), ("再", "任何"), ("再", "一次"), ("覺", "得"), ("覺", "的")]:
        c_bi = final_bigrams.get((w1, w2))
        c_bo = prob_to_cost(p_unig[w2]) + backoff_weights.get(w1, 0.5) if w2 in p_unig else None
        print(f"  bi({w1} -> {w2}): {f'{c_bi:.3f}' if c_bi is not None else 'backoff'} (bo={f'{c_bo:.3f}' if c_bo is not None else 'n/a'})")
    for w0, w1, w2 in [("是", "一部", "經典"), ("是", "一步", "經典"), ("一部", "經典", "名作")]:
        print(f"  tri({w0}, {w1} -> {w2}): {final_trigrams.get((w0, w1, w2))}")

    # 12. Intern string table & syllable table for ZYLX v2
    print("\nBuilding ZYLX v2 interned tables...")
    str_to_id: dict[str, int] = {}
    strings: list[str] = []

    def get_str_id(s: str) -> int:
        sid = str_to_id.get(s)
        if sid is None:
            sid = len(strings)
            str_to_id[s] = sid
            strings.append(s)
        return sid

    get_str_id(BOS)
    get_str_id(EOS)
    for w, _, _ in final_entries:
        get_str_id(w)
    for w1, w2 in final_bigrams:
        get_str_id(w1)
        get_str_id(w2)
    for w0, w1, w2 in final_trigrams:
        get_str_id(w0)
        get_str_id(w1)
        get_str_id(w2)

    syl_to_id: dict[str, int] = {}
    syllables_list: list[str] = []

    def get_syl_id(s: str) -> int:
        sid = syl_to_id.get(s)
        if sid is None:
            sid = len(syllables_list)
            syl_to_id[s] = sid
            syllables_list.append(s)
        return sid

    encoded_entries = []
    for word, zhuyin, cost in final_entries:
        wid = get_str_id(word)
        syl_ids = [get_syl_id(s) for s in zhuyin.split() if s]
        encoded_entries.append((wid, cost, syl_ids))

    string_count = len(strings)
    syl_count = len(syllables_list)
    assert syl_count < 65536, f"Too many unique syllables: {syl_count}"

    # CSR Bigrams
    bi_rows: list[list[tuple[int, float]]] = [[] for _ in range(string_count)]
    for (w1, w2), cost in final_bigrams.items():
        bi_rows[str_to_id[w1]].append((str_to_id[w2], cost))

    bi_row_offsets = [0]
    bi_next_ids: list[int] = []
    bi_costs: list[float] = []
    for row in bi_rows:
        row.sort(key=lambda x: x[0])
        for nid, cost in row:
            bi_next_ids.append(nid)
            bi_costs.append(cost)
        bi_row_offsets.append(len(bi_next_ids))

    # CSR Trigrams
    tri_map: dict[int, list[tuple[int, float]]] = defaultdict(list)
    for (w0, w1, w2), cost in final_trigrams.items():
        ctx_key = (str_to_id[w0] << 32) | str_to_id[w1]
        tri_map[ctx_key].append((str_to_id[w2], cost))

    tri_ctx_keys = sorted(tri_map.keys())
    tri_row_offsets = [0]
    tri_next_ids: list[int] = []
    tri_costs: list[float] = []
    for ck in tri_ctx_keys:
        row = tri_map[ck]
        row.sort(key=lambda x: x[0])
        for nid, cost in row:
            tri_next_ids.append(nid)
            tri_costs.append(cost)
        tri_row_offsets.append(len(tri_next_ids))

    # Backoff array (indexed by wordId, -1.0 means absent)
    bo_arr = [-1.0] * string_count
    for w1, alpha in backoff_weights.items():
        if w1 in str_to_id:
            bo_arr[str_to_id[w1]] = float(alpha)

    # 13. Serialize ZYLX v2 binary
    buf = bytearray()
    buf.extend(
        struct.pack(
            "<4sHHIIIIIII",
            b"ZYLX",
            2,
            0,
            string_count,
            syl_count,
            len(encoded_entries),
            len(bi_next_ids),
            len(tri_ctx_keys),
            len(tri_next_ids),
            string_count,
        )
    )

    for s in strings:
        sb = s.encode("utf-8")
        buf.extend(struct.pack("<H", len(sb)))
        buf.extend(sb)

    for s in syllables_list:
        sb = s.encode("utf-8")
        buf.append(len(sb))
        buf.extend(sb)

    for wid, cost, syl_ids in encoded_entries:
        buf.extend(struct.pack("<IfB", wid, cost, len(syl_ids)))
        if syl_ids:
            buf.extend(struct.pack(f"<{len(syl_ids)}H", *syl_ids))

    if bi_next_ids:
        buf.extend(struct.pack(f"<{len(bi_row_offsets)}I", *bi_row_offsets))
        buf.extend(struct.pack(f"<{len(bi_next_ids)}I", *bi_next_ids))
        buf.extend(struct.pack(f"<{len(bi_costs)}f", *bi_costs))

    if tri_next_ids:
        buf.extend(struct.pack(f"<{len(tri_ctx_keys)}Q", *tri_ctx_keys))
        buf.extend(struct.pack(f"<{len(tri_row_offsets)}I", *tri_row_offsets))
        buf.extend(struct.pack(f"<{len(tri_next_ids)}I", *tri_next_ids))
        buf.extend(struct.pack(f"<{len(tri_costs)}f", *tri_costs))

    buf.extend(struct.pack(f"<{len(bo_arr)}f", *bo_arr))

    for out_dir in OUTPUT_DIRS:
        bin_path = os.path.join(out_dir, "lexicon.bin")
        with open(bin_path, "wb") as f:
            f.write(buf)
        print(
            f"Saved ZYLX v2 lexicon to {bin_path}: "
            f"{len(buf):,} bytes ({len(buf)/(1024*1024):.2f} MB)"
        )

    print(
        f"Stats: strings={string_count:,}, syllables={syl_count:,}, "
        f"entries={len(encoded_entries):,}, bigrams={len(bi_next_ids):,}, "
        f"triCtx={len(tri_ctx_keys):,}, trigrams={len(tri_next_ids):,}"
    )
    print(f"Total build time: {time.time() - t0:.2f}s")


if __name__ == "__main__":
    main()
