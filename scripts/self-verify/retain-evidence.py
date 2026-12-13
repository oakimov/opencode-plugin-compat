"""Keep only scoring diagnostics from a private, transient provider trace."""
import re
import sys
from pathlib import Path

TRACE_PREFIX = re.compile(r"^\[[\dT:.Z+-]+\] (?:#\d+ )?")
RUN_FIELDS = {
    "checkpointLen": r"\d+",
    "reset": r"true|false",
    "systemPromptLen": r"\d+",
    "requestContextReused": r"true|false",
    "tools": r"\d+",
    "incomingTools": r"\d+",
}
RUN_IDENTITIES = ("conversation", "conversationId", "conversationGroupId", "cascadeIdHash")
TOOL_NAME = r"[A-Za-z_][\w.-]*"


def field(line, name):
    match = re.search(rf"(?<!\S){name}=(\S+)", line)
    return match[1] if match else ""


def retain(source, destination):
    identities = {}
    archives = sorted(
        (p for p in source.parent.glob(f"{source.name}.*")
         if p.suffix[1:].isdecimal() and p.is_file() and not p.is_symlink()),
        key=lambda p: int(p.suffix[1:]),
        reverse=True,
    )
    with destination.open("w", encoding="utf-8") as output:
        for file in [*archives, source]:
            if not file.is_file() or file.is_symlink():
                continue
            with file.open(encoding="utf-8", errors="replace") as log:
                for raw in log:
                    line = TRACE_PREFIX.sub("", raw.strip())
                    evidence = project(line, identities)
                    if evidence:
                        print(evidence, file=output)


def project(line, identities):
    boundary = "self-verify: follow-up boundary"
    if line == boundary or line.startswith(boundary + " main="):
        main_group = field(line, "main")
        if not main_group:
            return boundary
        alias = identities.setdefault(main_group, len(identities) + 1)
        return f"{boundary} main=run-{alias}"
    for provider in ("cursor", "devin"):
        if line.startswith(f"--- {provider}-provider debug"):
            return f"--- {provider}-provider debug"
    for marker in ("outbound Run:", "cache diagnosis:"):
        if line.startswith(marker):
            fields = []
            for name in RUN_IDENTITIES:
                value = field(line, name)
                if value:
                    alias = identities.setdefault(value, len(identities) + 1)
                    fields.append(f"{name}=run-{alias}")
            patterns = RUN_FIELDS if marker == "outbound Run:" else {
                "continuity": r"warm|cold",
                "coldReason": r"[a-z-]+",
                "prefixHash": r"[0-9a-f]{1,64}",
                "perModelCallCache": r"unavailable",
            }
            for name, pattern in patterns.items():
                value = field(line, name)
                if re.fullmatch(pattern, value):
                    fields.append(f"{name}={value}")
            return " ".join([marker, *fields])
    if line.startswith("extractTools:"):
        # Catalog payloads are used by the actor before retention.
        return "extractTools:"
    if line.startswith("turn usage validation:"):
        return "turn usage validation: status=ok" if field(line, "status") == "ok" else "turn usage validation: status=error"
    if line.startswith("exec: EMITTED tool-call"):
        name = field(line, "toolName") or field(line, "name")
        if re.fullmatch(TOOL_NAME, name):
            return f"exec: EMITTED tool-call toolName={name}"
        return "exec: EMITTED tool-call"
    if line.startswith("exec: REFUSED allowTools=false"):
        return "exec: REFUSED allowTools=false"
    if line.startswith("recovery: host-result-delivered"):
        return "recovery: host-result-delivered"
    if line.startswith("exec: binary write STAGED"):
        quoted = r'"(?:[^"\\]|\\.)*"|\S+'
        paths = re.search(rf"requested=({quoted})\s+target=({quoted})", line)
        if paths:
            equal = paths[1] == paths[2]
            return f"binary write STAGED requested=image-target target={'image-target' if equal else 'different-target'}"
    if line.startswith("create_plan:"):
        outcome = re.search(r"\bapproval=(yes|no) outcome=(approved|declined)\b", line)
        if outcome:
            return f"create_plan: {outcome[0]}"
    return None


if __name__ == "__main__":
    retain(*(Path(arg) for arg in sys.argv[1:]))
