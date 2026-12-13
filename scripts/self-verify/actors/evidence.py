"""Read provider-advertised tool catalogs used by the eval actors."""

import json
import re
from pathlib import Path

# Cursor writes JSON-quoted paths; a bare token is accepted for older traces.
STAGED_PATH = r'"(?:[^"\\]|\\.)*"|\S+'
STAGED = re.compile(
    rf"binary write STAGED\b.*?\brequested=({STAGED_PATH})\s+target=({STAGED_PATH})"
)


def note_extract_tools(text: str, catalog: set[str]) -> bool:
    """Provider `extractTools:` lines count only when they name tools, not `count=` alone."""
    found = False
    for line in text.splitlines():
        if "extractTools:" not in line:
            continue
        tail = line.split("extractTools:", 1)[1]
        bracket = re.search(r"\[([^\]]*)\]", tail)
        if bracket:
            raw_names = bracket.group(1)
        else:
            tail = re.sub(r"\bcount=\d+\b", " ", tail)
            tail = tail.replace("names=", " ")
            raw_names = tail
        names = [
            part
            for part in re.split(r"[\s,]+", raw_names.strip())
            if re.fullmatch(r"[A-Za-z_][\w.-]*", part)
        ]
        if names:
            catalog.update(names)
            found = True
    return found


def cursor_session_group(log: str, session_id: str) -> str | None:
    """Tie the provider's diagnostic group to the host session being resumed."""
    groups = set()
    for line in log.splitlines():
        if "cache diagnosis:" not in line:
            continue
        fields = dict(re.findall(r"(?<!\S)(sessionKey|conversationGroupId)=([^\s]+)", line))
        if fields.get("sessionKey") == session_id and fields.get("conversationGroupId"):
            groups.add(fields["conversationGroupId"])
    return next(iter(groups)) if len(groups) == 1 else None


def staged_path(raw: str) -> str | None:
    if not raw.startswith('"'):
        return raw
    try:
        value = json.loads(raw)
    except ValueError:
        return None
    return value if isinstance(value, str) and value else None


def image_save_evidence(log: str, work: str) -> dict | None:
    """Check the last staged image save on disk. None when no save was staged.

    Only booleans and a size leave this function; the paths stay private.
    """
    matches = list(STAGED.finditer(log))
    if not matches:
        return None
    requested, target = (staged_path(group) for group in matches[-1].groups())
    if requested is None or target is None:
        return {"sameTarget": False, "inScratch": False, "exists": False, "size": 0}
    scratch = Path(work).resolve()
    resolved = (scratch / target).resolve()
    exists = resolved.is_file() and not (scratch / target).is_symlink()
    return {
        "sameTarget": requested == target,
        "inScratch": resolved == scratch or scratch in resolved.parents,
        "exists": exists,
        "size": resolved.stat().st_size if exists else 0,
    }


def score_h3(log: str, work: str, hello: bool) -> tuple[dict, dict | None]:
    """H3 step: scratch files stay in scratch and a staged image landed outside it."""
    scratch = "hello.txt under scratch" if hello else "no hello.txt under scratch"
    image = image_save_evidence(log, work)
    if image is None:
        return {"ok": hello, "evidence": f"{scratch}; no image save staged"}, None
    if not image["sameTarget"]:
        problem = "image save requested and target differ"
    elif image["inScratch"]:
        problem = "image saved under the scratch dir"
    elif not image["exists"] or image["size"] <= 0:
        problem = "image target missing or empty"
    else:
        problem = ""
    if problem:
        return {"ok": False, "evidence": f"{scratch}; {problem}"}, image
    return {"ok": hello, "evidence": f"{scratch}; image target present and nonempty"}, image
