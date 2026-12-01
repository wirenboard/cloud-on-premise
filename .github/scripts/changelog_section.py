"""Start Release: date the version's CHANGELOG section, or add one with the given entry."""
import datetime
import os
import pathlib
import re

RU_HEADINGS = {"Added": "Добавлено", "Changed": "Изменено", "Fixed": "Исправлено"}


def update(text, version, heading, entry, today):
    written = re.compile(rf"^## \[{re.escape(version)}\][^\n]*$", re.M)
    if written.search(text):
        return written.sub(f"## [{version}] - {today}", text, count=1)

    section = f"## [{version}] - {today}\n\n### {heading}\n\n- {entry}\n\n"
    m = re.search(r"^## \[", text, re.M)
    if m:
        return text[:m.start()] + section + text[m.start():]
    sep = "" if text.endswith("\n\n") else ("\n" if text.endswith("\n") else "\n\n")
    return text + sep + section


def main():
    version = os.environ["NEW_VERSION"]
    en_head = os.environ["CHANGELOG_SECTION"]
    today = os.environ.get("RELEASE_DATE") or datetime.date.today().isoformat()
    targets = [
        ("CHANGELOG.md", RU_HEADINGS[en_head], os.environ.get("CHANGELOG_ENTRY", "").strip() or "TODO"),
        ("CHANGELOG_EN.md", en_head, os.environ.get("CHANGELOG_ENTRY_EN", "").strip() or "TODO"),
    ]
    for path_str, heading, entry in targets:
        p = pathlib.Path(path_str)
        if not p.exists():
            print(f"WARN: {path_str} does not exist — skipping")
            continue
        p.write_text(update(p.read_text(encoding="utf-8"), version, heading, entry, today), encoding="utf-8")
        print(f"==> Updated {path_str}")


if __name__ == "__main__":
    main()
