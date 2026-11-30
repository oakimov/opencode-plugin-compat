"""Read provider-advertised tool catalogs used by the eval actors."""

import re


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
