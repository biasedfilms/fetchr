#!/usr/bin/python3
"""A deterministic extractor inventory backed by the loopback media server."""
from pathlib import Path
import json
import shutil
import sys
from urllib.parse import urlsplit
from urllib.request import urlopen

args = sys.argv[1:]
if "--version" in args:
    print("2026.12.12")
    raise SystemExit(0)

parsed = urlsplit(args[-1])
base = f"{parsed.scheme}://{parsed.netloc}"
formats = [
    {"format_id": "a-en", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "language": "en"},
    {"format_id": "a-id", "ext": "m4a", "vcodec": "none", "acodec": "mp4a.40.2", "language": "id"},
    {"format_id": "v180", "ext": "mp4", "height": 180, "fps": 24, "vcodec": "avc1", "acodec": "none"},
    {"format_id": "v4320", "ext": "mp4", "height": 4320, "fps": 1, "vcodec": "avc1", "acodec": "none"},
]
if "-J" in args:
    if parsed.path == "/playlist":
        first, last = map(int, args[args.index("--playlist-items") + 1].split(":"))
        entries = []
        for number in range(first, min(last, 1000) + 1):
            if number % 13 == 0:
                entries.append(None)
            else:
                item = number if number % 7 != 0 else number - 1
                entries.append({"id": f"media-{item}", "title": f"Item {item}", "url": f"{base}/item/{item}"})
        print(json.dumps({"_type": "playlist", "title": "Loopback 1000", "playlist_count": 1000, "entries": entries}))
    else:
        print(json.dumps({
            "id": parsed.path.split("/")[-1], "title": "Suara Manado", "uploader": "Synthetic fixture",
            "extractor_key": "Synthetic", "duration": 6, "formats": formats,
            "chapters": [{"title": "Middle", "start_time": 1.2, "end_time": 3.7}],
            "subtitles": {"en": [{"name": "English captions"}]},
            "automatic_captions": {"id": [{"name": "Indonesian automatic"}]},
        }))
    raise SystemExit(0)

directory = Path(args[args.index("-P") + 1])


def fetch(name, destination):
    with urlopen(base + "/" + name, timeout=5) as source, destination.open("wb") as target:
        shutil.copyfileobj(source, target)


if "--skip-download" in args:
    if "--write-subs" in args:
        fetch("captions.vtt", directory / "side.en.vtt")
    if "--write-thumbnail" in args:
        fetch("cover.jpg", directory / "side.jpg")
    raise SystemExit(0)

selector = args[args.index("-f") + 1]
streams = {
    "all[format_id=a-en]": ("english.m4a", "m4a"),
    "all[format_id=a-id]": ("indonesian.m4a", "m4a"),
    "all[format_id=v180]": ("video.mp4", "mp4"),
    "all[format_id=v4320]": ("8k.mp4", "mp4"),
}
name, suffix = streams[selector]
file = directory / f"media.{suffix}"
fetch(name, file)
print("F_EVENT " + json.dumps({"status": "downloading", "downloaded_bytes": file.stat().st_size, "total_bytes": file.stat().st_size}))
print("F_PATH " + json.dumps(str(file)))
