#!/usr/bin/env python3
"""04c_llm_screen_candidates.py — Claude pre-screen of borderline entity pairs.

Reads the review candidates written by 04b and asks Claude whether each pair
names the same entity *on nominal evidence alone*. Claude's merge calls are
not applied directly: they go to a human review queue, and only promoted
decisions reach code/dicts/entity_overrides.csv, which 04b reads on its next
run.

Ground rules given to the model (from the project's disambiguation plan):
  1. Precision over recall: when in doubt, the pair is NOT merged.
  2. Nominal evidence only: spelling, formatting, word order, abbreviation,
     or an elaborated/subunit name. Never outside knowledge that two
     differently named things are the same organization (renamings, mergers,
     "X is now called Y").

Modes (run from the repo root):
  pilot N    screen the first N unscreened pairs synchronously (start here,
             with ~50, and read the reasons)
  submit     submit every unscreened pair as one Message Batch (50% price);
             the batch id is saved so `collect` can fetch it later
  collect    fetch finished batches and append results to llm_screen.csv
  queue      build human_review_queue.csv from Claude's SAME/SUBUNIT calls:
             every cross-region call, plus a random sample from each
             within-region stratum (review_group): region_sample
             (non-plural pairs, REVIEW_SAMPLE_N, default 200) and three
             singular/plural strata (PLURAL_SAMPLE_N each, default 40):
             plural_inner (plural word inside the name), plural_head_geo
             (plural last word is a geographic feature: creek, river, ...),
             plural_head_other (everything else). FULL_REVIEW=<group,...>
             queues every call of those groups (use after a failed sample)
  promote    read the filled-in queue, report each stratum's sample
             precision, and write decisions to code/dicts/entity_overrides.csv.
             Human decisions always go in. A stratum's unsampled Claude calls
             go in only if its sample is fully decided and its precision is
             at least ACCEPT_PRECISION (default 0.97).
  status     print counts

Files (tijuanabox/core_data/entity_resolution/):
  review_candidates.csv    from 04b (input)
  llm_screen.csv           one row per screened pair (append-only)
  llm_batches.json         submitted batch ids + custom_id -> pair_key map
  human_review_queue.csv   fill `human_decision` with merge / no_merge /
                           parent_a / parent_b / generic (not a named entity)

Env: ANTHROPIC_API_KEY (or `ant auth login`), CLAUDE_MODEL (default
claude-haiku-5-5), CLAUDE_EFFORT (default medium), CLOBBER=1 re-screens pairs
already in llm_screen.csv.
"""

import hashlib
import json
import os
import random
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

import pandas as pd

ER_DIR = Path("tijuanabox/core_data/entity_resolution")
CLEAN_DIR = Path("tijuanabox/core_data/plan_txts_clean")
CANDIDATES = ER_DIR / "review_candidates.csv"
SCREEN = ER_DIR / "llm_screen.csv"
BATCHES = ER_DIR / "llm_batches.json"
QUEUE = ER_DIR / "human_review_queue.csv"
OVERRIDES = Path("code/dicts/entity_overrides.csv")

MODEL = os.environ.get("CLAUDE_MODEL", "claude-haiku-5-5")
EFFORT = os.environ.get("CLAUDE_EFFORT", "medium")
CLOBBER = os.environ.get("CLOBBER", "0").lower() in ("1", "true", "yes")
REVIEW_SAMPLE_N = int(os.environ.get("REVIEW_SAMPLE_N", "200"))
ACCEPT_PRECISION = float(os.environ.get("ACCEPT_PRECISION", "0.97"))
# Rules never sent to the model. cross_region_exact pairs are one identical
# name pooled across regions, so A and B look the same and the model just
# says SAME (including role names like coordinating_committee); those names
# stay unmerged across regions instead.
SKIP_RULES = {r.strip() for r in os.environ.get("SKIP_RULES", "cross_region_exact").split(",")
              if r.strip()}
# Singular/plural pairs are riskier than other variants (kings_river vs.
# kings_rivers can be one feature vs. a set), and the risk depends on where the
# plural falls, so within-region plural calls are sampled and accepted per
# stratum (see plural_stratum) instead of pooled with the other calls.
PLURAL_SAMPLE_N = int(os.environ.get("PLURAL_SAMPLE_N", "40"))
PLURAL_RULES = {"plural"}
# Strata whose sample failed: `queue` then puts every call of these in the
# queue for full review (e.g. FULL_REVIEW=plural_head_other).
FULL_REVIEW = {g.strip() for g in os.environ.get("FULL_REVIEW", "").split(",") if g.strip()}
GEO_HEADS = set("""aqueduct aquifer avenue basin bay canal canyon creek dam drain
fault flat forest formation hill island lake meadow mesa mountain nevada park
peak pine plain range reservoir ridge river sierra slough spring street
subarea subbasin upland valley watershed wetland zone""".split())
SNIPPETS_PER_NAME = 2
SNIPPET_CHARS = 160

SCREEN_COLS = ["pair_key", "scope", "rule", "region_a", "name_a", "region_b",
               "name_b", "decision", "confidence", "reason", "model", "screened_at"]

SYSTEM_PROMPT = """You review candidate pairs of entity names extracted from California Integrated Regional Water Management (IRWM) plans. For each pair, decide whether the two names refer to the same entity based ONLY on the names themselves and the short text snippets provided.

Rules:
1. Nominal evidence only. Two names are SAME when the strings themselves show they are the same name: a misspelling, a plural or possessive form, different word order ("County of Yolo" / "Yolo County"), a standard abbreviation or acronym spelled out in the snippets, a "California" / "U.S." jurisdiction prefix on the same agency name, or text-extraction debris (a stray trailing word, a missing space).
2. Do NOT use outside knowledge that differently named things are the same organization (renamings, mergers, successor agencies, an agency "now known as" another). If the strings do not show it, the answer is DIFFERENT or UNSURE.
3. A body within another body is a SUBUNIT, not SAME: a board, committee, division, department, or office of a named organization ("X Water District Board of Directors" is a subunit of "X Water District"). Use SUBUNIT_A_OF_B when name A is the subunit of name B, SUBUNIT_B_OF_A for the reverse.
4. Different numbers, directions (North/South, Upper/Lower), places, or kinds of body (a county vs. that county's water agency; a river vs. the agency named after it; a plan vs. the group that wrote it) mean DIFFERENT.
5. A plural or collective form ("Regional Water Quality Control Boards") that refers to several entities is DIFFERENT from a single one.
6. Precision matters more than recall: a wrong merge corrupts the network, while a missed merge only leaves a duplicate. When you are not confident, answer UNSURE.

Names are lowercased with words joined by underscores; "raw" shows how the name appeared in the documents. Snippets may be missing or noisy."""

OUTPUT_SCHEMA = {
    "type": "object",
    "properties": {
        "decision": {"type": "string",
                     "enum": ["SAME", "SUBUNIT_A_OF_B", "SUBUNIT_B_OF_A",
                              "DIFFERENT", "UNSURE"]},
        "confidence": {"type": "string", "enum": ["high", "medium", "low"]},
        "reason": {"type": "string"},
    },
    "required": ["decision", "confidence", "reason"],
    "additionalProperties": False,
}


# --- inputs -----------------------------------------------------------------

def load_candidates():
    if not CANDIDATES.exists():
        sys.exit(f"{CANDIDATES} not found. Run code/04b_build_entity_crosswalk.R first.")
    df = pd.read_csv(CANDIDATES, dtype=str, keep_default_na=False)
    return df[~df["rule"].isin(SKIP_RULES)]


def load_screen():
    if SCREEN.exists():
        return pd.read_csv(SCREEN, dtype=str, keep_default_na=False)
    return pd.DataFrame(columns=SCREEN_COLS)


def unscreened(cands, screen):
    if CLOBBER:
        return cands
    done = set(screen["pair_key"])
    return cands[~cands["pair_key"].isin(done)]


_text_cache = {}


def region_text(region):
    """All cleaned page text for a region's plans (cached)."""
    if region not in _text_cache:
        files = sorted(CLEAN_DIR.glob(f"{region}_[0-9][0-9][0-9][0-9]_*.parquet"))
        parts = []
        for f in files:
            try:
                parts.extend(t for t in pd.read_parquet(f, columns=["text"])["text"] if isinstance(t, str))
            except Exception as e:  # unreadable parquet: no snippets from it
                print(f"  warning: could not read {f.name}: {e}", file=sys.stderr)
        _text_cache[region] = "\n".join(parts)
    return _text_cache[region]


def snippets(region, raw):
    """Up to SNIPPETS_PER_NAME short contexts where a raw surface form occurs."""
    out = []
    txt = region_text(region)
    for surface in [s.strip() for s in raw.split("|") if s.strip()][:2]:
        toks = [re.escape(t) for t in re.split(r"[_\s]+", surface) if t]
        if not toks:
            continue
        pat = re.compile(r"\b" + r"[\s\W]+".join(toks) + r"\b", re.IGNORECASE)
        for m in pat.finditer(txt):
            a = max(0, m.start() - SNIPPET_CHARS)
            b = min(len(txt), m.end() + SNIPPET_CHARS)
            out.append(" ".join(txt[a:b].split()))
            if len(out) >= SNIPPETS_PER_NAME:
                return out
    return out


def pair_prompt(row):
    def side(s):
        return {
            "name": row[f"name_{s}"],
            "raw": row.get(f"raw_{s}", ""),
            "entity_family": row.get(f"family_{s}", ""),
            "regions": row[f"region_{s}"].split(";"),
            "plan_years": row.get(f"rys_{s}", ""),
            "mentions": row.get(f"apps_{s}", ""),
            "alias_source": row.get(f"alias_src_{s}", ""),
            "snippets": snippets(row[f"region_{s}"].split(";")[0],
                                 row.get(f"raw_{s}", "") or row[f"name_{s}"]),
        }
    payload = {"candidate_rule": row["rule"], "scope": row["scope"],
               "A": side("a"), "B": side("b")}
    return ("Decide whether A and B name the same entity under the rules.\n\n"
            + json.dumps(payload, indent=1, ensure_ascii=False))


def request_params(row):
    return {
        "model": MODEL,
        "max_tokens": 4000,
        "system": SYSTEM_PROMPT,
        "output_config": {"effort": EFFORT,
                          "format": {"type": "json_schema", "schema": OUTPUT_SCHEMA}},
        "messages": [{"role": "user", "content": pair_prompt(row)}],
    }


def custom_id(pair_key):
    return "p" + hashlib.sha1(pair_key.encode("utf-8")).hexdigest()[:40]


def parse_message(msg):
    """-> (decision, confidence, reason). Refusals and bad output are UNSURE."""
    if msg.stop_reason == "refusal":
        return "UNSURE", "low", "model refused"
    text = next((b.text for b in msg.content if b.type == "text"), "")
    try:
        d = json.loads(text)
        return d["decision"], d["confidence"], d["reason"]
    except (json.JSONDecodeError, KeyError, TypeError):
        return "UNSURE", "low", f"unparseable output (stop_reason={msg.stop_reason})"


def append_screen(rows):
    if not rows:
        return
    screen = load_screen()
    new = pd.DataFrame(rows, columns=SCREEN_COLS)
    if CLOBBER:
        screen = screen[~screen["pair_key"].isin(new["pair_key"])]
    out = pd.concat([screen, new], ignore_index=True).drop_duplicates("pair_key", keep="last")
    ER_DIR.mkdir(parents=True, exist_ok=True)
    tmp = SCREEN.with_suffix(".csv.tmp")
    out.to_csv(tmp, index=False)
    tmp.replace(SCREEN)


def screen_row(row, decision, confidence, reason):
    return [row["pair_key"], row["scope"], row["rule"], row["region_a"], row["name_a"],
            row["region_b"], row["name_b"], decision, confidence, reason, MODEL,
            datetime.now(timezone.utc).isoformat(timespec="seconds")]


def client():
    import anthropic
    return anthropic.Anthropic()


# --- modes ------------------------------------------------------------------

def mode_pilot(n):
    cands = unscreened(load_candidates(), load_screen()).head(n)
    if cands.empty:
        print("Nothing to screen.")
        return
    c = client()
    rows = []
    for i, (_, row) in enumerate(cands.iterrows(), 1):
        msg = c.messages.create(**request_params(row))
        dec, conf, why = parse_message(msg)
        print(f"[{i}/{len(cands)}] {row['name_a']} ~ {row['name_b']} ({row['rule']}): {dec}/{conf} - {why}")
        rows.append(screen_row(row, dec, conf, why))
    append_screen(rows)
    print(f"Appended {len(rows)} row(s) to {SCREEN}")


def mode_submit():
    from anthropic.types.message_create_params import MessageCreateParamsNonStreaming
    from anthropic.types.messages.batch_create_params import Request

    cands = unscreened(load_candidates(), load_screen())
    if cands.empty:
        print("Nothing to screen.")
        return
    print(f"Building {len(cands)} request(s) (with text snippets)...")
    reqs, idmap = [], {}
    for _, row in cands.iterrows():
        cid = custom_id(row["pair_key"])
        idmap[cid] = row.to_dict()
        reqs.append(Request(custom_id=cid,
                            params=MessageCreateParamsNonStreaming(**request_params(row))))
    batch = client().messages.batches.create(requests=reqs)
    state = json.loads(BATCHES.read_text()) if BATCHES.exists() else {}
    state[batch.id] = {"submitted": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                       "model": MODEL, "n": len(reqs), "collected": False, "pairs": idmap}
    BATCHES.write_text(json.dumps(state))
    print(f"Submitted batch {batch.id} ({len(reqs)} requests). Run `collect` when it ends.")


def mode_collect():
    if not BATCHES.exists():
        print("No batches submitted.")
        return
    state = json.loads(BATCHES.read_text())
    c = client()
    for bid, info in state.items():
        if info.get("collected"):
            continue
        b = c.messages.batches.retrieve(bid)
        if b.processing_status != "ended":
            print(f"{bid}: {b.processing_status} ({b.request_counts.processing} processing)")
            continue
        rows, retry = [], 0
        for res in c.messages.batches.results(bid):
            row = info["pairs"].get(res.custom_id)
            if row is None:
                continue
            if res.result.type == "succeeded":
                dec, conf, why = parse_message(res.result.message)
                rows.append(screen_row(row, dec, conf, why))
            else:
                retry += 1   # errored / canceled / expired: left unscreened
        append_screen(rows)
        info["collected"] = True
        print(f"{bid}: collected {len(rows)} result(s); {retry} not completed "
              "(they stay unscreened; `submit` again to retry)")
    BATCHES.write_text(json.dumps(state))


MERGE_CALLS = {"SAME", "SUBUNIT_A_OF_B", "SUBUNIT_B_OF_A"}


def plural_stratum(a, b):
    """Where the singular/plural difference falls: inside the name (low risk),
    on a geographic head noun, or anywhere else."""
    ta, tb = a.split("_"), b.split("_")
    if len(ta) == len(tb):
        diff = [i for i in range(len(ta)) if ta[i] != tb[i]]
        if len(diff) == 1:
            i = diff[0]
            if i < len(ta) - 1:
                return "plural_inner"
            if min(ta[i], tb[i], key=len) in GEO_HEADS:
                return "plural_head_geo"
    return "plural_head_other"


def stratum(r):
    """review_group of a Claude merge call; within-region strata are sampled."""
    if r["scope"] != "region":
        return "cross_region"
    if r["rule"] in PLURAL_RULES:
        return plural_stratum(r["name_a"], r["name_b"])
    return "region_sample"


def sample_size(group):
    return REVIEW_SAMPLE_N if group == "region_sample" else PLURAL_SAMPLE_N


def merge_calls(screen):
    calls = screen[screen["decision"].isin(MERGE_CALLS)
                   & ~screen["rule"].isin(SKIP_RULES)].copy()
    calls["review_group"] = [stratum(r) for _, r in calls.iterrows()]
    return calls


# The reviewer reads the columns up to human_note; everything after is
# bookkeeping that `promote` needs (pair_key, full region lists, raw call).
READER_COLS = ["row", "review_group", "where", "name_a", "name_b", "claude_says",
               "reason", "human_decision", "human_note"]
BOOKKEEPING_COLS = ["in_sample", "scope", "rule", "decision", "confidence",
                    "region_a", "region_b", "model", "screened_at", "pair_key"]
GROUP_ORDER = ["region_sample", "plural_inner", "plural_head_geo",
               "plural_head_other", "cross_region"]
CLAUDE_SAYS = {"SAME": "same entity -> merge",
               "SUBUNIT_B_OF_A": "B is part of A -> parent_a",
               "SUBUNIT_A_OF_B": "A is part of B -> parent_b"}


def where_label(r):
    def side(regions):
        rs = [x for x in str(regions).split(";") if x]
        return rs[0] if len(rs) == 1 else f"{len(rs)} regions"
    if r["scope"] == "region":
        return r["region_a"]
    return f"A: {side(r['region_a'])} / B: {side(r['region_b'])}"


def reader_layout(q):
    q = q.copy()
    q["where"] = q.apply(where_label, axis=1)
    q["claude_says"] = [f"{CLAUDE_SAYS.get(d, d)} ({c})"
                        for d, c in zip(q["decision"], q["confidence"])]
    rank = {g: i for i, g in enumerate(GROUP_ORDER)}
    q["_g"] = q["review_group"].map(lambda g: rank.get(g, len(rank)))
    q = q.sort_values(["_g", "name_a", "name_b"]).reset_index(drop=True)
    q["row"] = range(1, len(q) + 1)
    return q[READER_COLS + BOOKKEEPING_COLS]


def mode_queue():
    calls = merge_calls(load_screen())
    # only pairs 04b still proposes (e.g. not pairs whose names are now generic)
    calls = calls[calls["pair_key"].isin(load_candidates()["pair_key"])]
    if calls.empty:
        print("No SAME/SUBUNIT calls to review.")
        return
    old = pd.read_csv(QUEUE, dtype=str, keep_default_na=False) if QUEUE.exists() else None
    rng = random.Random(20261214)
    parts, summary = [], []
    for g, rows in calls.groupby("review_group", sort=True):
        if g == "cross_region" or g in FULL_REVIEW:   # reviewed in full
            parts.append(rows.assign(in_sample=False))
            summary.append(f"{g}: all {len(rows)}")
            continue
        pick = sorted(rng.sample(list(rows.index), min(sample_size(g), len(rows))))
        parts.append(rows.loc[pick].assign(in_sample=True))
        summary.append(f"{g}: {len(pick)} of {len(rows)}")
    q = pd.concat(parts)
    q["human_decision"] = ""
    q["human_note"] = ""
    if old is not None:  # keep decisions already made
        keep = old.set_index("pair_key")[["human_decision", "human_note"]]
        m = q["pair_key"].isin(keep.index)
        q.loc[m, "human_decision"] = keep.loc[q.loc[m, "pair_key"], "human_decision"].values
        q.loc[m, "human_note"] = keep.loc[q.loc[m, "pair_key"], "human_note"].values
    q = reader_layout(q)
    q.to_csv(QUEUE, index=False)
    print(f"Wrote {QUEUE} ({len(q)} rows): " + "; ".join(summary) + "\n"
          "Fill human_decision with: merge / no_merge / parent_a (A is the parent of B) / "
          "parent_b / generic")


def regions_for_override(r):
    """Cross-region rows list several regions; their decisions use "*"."""
    if r["scope"] != "region":
        return "*", "*"
    return r["region_a"], r["region_b"]


def llm_to_override(r, source):
    d = r["decision"]
    ra, rb = regions_for_override(r)
    r = dict(r, region_a=ra, region_b=rb)
    base = {"region_a": r["region_a"], "region_b": r["region_b"], "source": source,
            "note": f"{r['rule']}: {r.get('reason', '')}"[:300]}
    if d == "SAME":
        return dict(base, name_a=r["name_a"], name_b=r["name_b"], decision="merge")
    if d == "SUBUNIT_A_OF_B":   # B is the parent
        return dict(base, name_a=r["name_b"], name_b=r["name_a"], decision="parent",
                    region_a=r["region_b"], region_b=r["region_a"])
    if d == "SUBUNIT_B_OF_A":
        return dict(base, name_a=r["name_a"], name_b=r["name_b"], decision="parent")
    return None


def human_to_override(r):
    h = r["human_decision"].strip().lower()
    ra, rb = regions_for_override(r)
    r = dict(r, region_a=ra, region_b=rb)
    base = {"region_a": r["region_a"], "region_b": r["region_b"], "source": "human",
            "note": r.get("human_note", "")}
    if h == "merge":
        return dict(base, name_a=r["name_a"], name_b=r["name_b"], decision="merge")
    if h == "no_merge":
        return dict(base, name_a=r["name_a"], name_b=r["name_b"], decision="no_merge")
    if h == "parent_a":
        return dict(base, name_a=r["name_a"], name_b=r["name_b"], decision="parent")
    if h == "parent_b":
        return dict(base, name_a=r["name_b"], name_b=r["name_a"], decision="parent",
                    region_a=r["region_b"], region_b=r["region_a"])
    if h == "generic":   # neither name is a named entity: one row per name
        return [dict(base, name_a=r["name_a"], name_b="", region_b="", decision="generic"),
                dict(base, name_a=r["name_b"], name_b="", region_a=r["region_b"],
                     region_b="", decision="generic")]
    return None


def agrees(r):
    h, d = r["human_decision"].strip().lower(), r["decision"]
    return ((h == "merge" and d == "SAME") or (h == "parent_a" and d == "SUBUNIT_B_OF_A")
            or (h == "parent_b" and d == "SUBUNIT_A_OF_B"))


def mode_promote():
    if not QUEUE.exists():
        sys.exit("No review queue yet; run `queue` first.")
    q = pd.read_csv(QUEUE, dtype=str, keep_default_na=False)
    hd = q["human_decision"].str.strip().str.lower()
    decided = q[hd.isin(["merge", "no_merge", "parent_a", "parent_b", "generic"])]
    new = []
    for _, r in decided.iterrows():
        o = human_to_override(r)
        new += o if isinstance(o, list) else ([o] if o else [])

    # Each within-region stratum stands or falls on its own sample.
    calls = merge_calls(load_screen())
    sampled = q[q["in_sample"] == "True"]
    for g, smp_all in sampled.groupby("review_group", sort=True):
        smp = smp_all[smp_all.index.isin(decided.index)]
        n_open = len(smp_all) - len(smp)
        if smp.empty:
            print(f"{g}: sample not started ({len(smp_all)} rows); its other calls NOT accepted")
            continue
        # "generic" rows say nothing about Claude's merge calls: not scored
        scored = smp[smp["human_decision"].str.strip().str.lower() != "generic"]
        prec = (sum(agrees(r) for _, r in scored.iterrows()) / len(scored)) if len(scored) else 0.0
        rest = calls[(calls["review_group"] == g) & ~calls["pair_key"].isin(q["pair_key"])]
        ok = prec >= ACCEPT_PRECISION and n_open == 0
        print(f"{g}: {len(smp)} decided, {n_open} undecided, precision {prec:.3f} "
              f"(threshold {ACCEPT_PRECISION}) -> {len(rest)} unsampled call(s) "
              + ("ACCEPTED" if ok else "NOT accepted"))
        if ok:
            new += [o for o in (llm_to_override(r, "llm") for _, r in rest.iterrows()) if o]
    if not new:
        print("Nothing to promote.")
        return
    ov = pd.read_csv(OVERRIDES, dtype=str, keep_default_na=False)
    add = pd.DataFrame(new)[list(ov.columns)]
    out = pd.concat([ov, add], ignore_index=True)
    out = out.drop_duplicates(["name_a", "region_a", "name_b", "region_b"], keep="last")
    out.to_csv(OVERRIDES, index=False)
    print(f"{OVERRIDES}: {len(ov)} -> {len(out)} row(s). Re-run 04b and 04d to apply.")


def mode_status():
    cands, screen = load_candidates(), load_screen()
    print(f"candidates: {len(cands)}   screened: {screen['pair_key'].isin(cands['pair_key']).sum()}"
          f"   unscreened: {len(unscreened(cands, screen))}")
    if len(screen):
        print(screen.groupby(["scope", "decision"]).size().to_string())


def main(argv):
    if not argv:
        sys.exit(__doc__)
    mode = argv[0]
    if mode == "pilot":
        mode_pilot(int(argv[1]) if len(argv) > 1 else 50)
    elif mode == "submit":
        mode_submit()
    elif mode == "collect":
        mode_collect()
    elif mode == "queue":
        mode_queue()
    elif mode == "promote":
        mode_promote()
    elif mode == "status":
        mode_status()
    elif mode == "dry-run":   # print one prompt without calling the API
        cands = unscreened(load_candidates(), load_screen())
        n = int(argv[1]) if len(argv) > 1 else 1
        for _, row in cands.head(n).iterrows():
            print(json.dumps(request_params(row), indent=1, ensure_ascii=False)[:4000])
    else:
        sys.exit(f"unknown mode {mode!r}\n\n{__doc__}")


if __name__ == "__main__":
    main(sys.argv[1:])
