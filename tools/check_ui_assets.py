"""Are the HUD icons visible to ANYONE but the owner?

WHY THIS EXISTS. On 2026-08-09 a player screenshot showed every HUD icon as a
broken-image square, while the owner's own client showed them perfectly. The
assets were private: Roblox served the owner the real thumbnail because they own
it, and served everyone else a placeholder.

It had already survived one "fix". `Config/Graphics` moved the icons from
`rbxassetid://` to `rbxthumb://` on the reasoning that "Roblox serves the rendered
thumbnail of an approved asset publicly". That is not true — `rbxthumb://`
respects the same permissions, so the change only fixed it for the one account
that owns the art.

It is also invisible from inside the game. A private asset's `rbxthumb://` request
SUCCEEDS: it loads the grey placeholder, so `ImageLabel.IsLoaded` is true and the
letter-glyph fallback never fires. The player just sees a broken square forever.

So the only honest check is from OUTSIDE the owner's account, which is what this
does: it asks Roblox's public thumbnail API anonymously and flags any asset that
comes back as the shared placeholder image.

Run:  python check_ui_assets.py
Exit code 1 if any asset is not publicly visible, so CI can gate on it.
"""
import json, re, os, sys, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
GRAPHICS = os.path.join(HERE, "..", "src", "shared", "Config", "Graphics.luau")
API = "https://thumbnails.roblox.com/v1/assets?format=Png&size=420x420&assetIds="

# Four different icons all resolving to this exact URL is what exposed the bug.
# It is Roblox's "you may not view this asset" image.
PLACEHOLDER = "https://t0.rbxcdn.com/180DAY-e5bef3179d5ce82a42fdc8ddc83a2ba9"


def ui_assets():
    """Every id under Graphics.UI, which is the block served to the HUD."""
    src = open(GRAPHICS, encoding="utf-8").read()
    block = src[src.index("\tUI = {"):]
    block = block[: block.index("\n\t}")]
    seen = {}
    for name, aid in re.findall(r"(\w+)\s*=\s*\w*[Tt]humbnail\((\d+)\)", block):
        seen.setdefault(aid, []).append(name)
    return seen


def main():
    assets = ui_assets()
    ids = ",".join(assets)
    with urllib.request.urlopen(API + ids, timeout=30) as r:
        data = json.load(r)

    bad = []
    for entry in data.get("data", []):
        aid = str(entry.get("targetId"))
        url = entry.get("imageUrl") or ""
        names = "/".join(assets.get(aid, ["?"]))
        # A private asset still reports state "Completed" — the request worked,
        # it just handed back the placeholder. Only the URL tells the truth.
        if url == PLACEHOLDER or not url:
            bad.append((names, aid))
            print(f"  PRIVATE  {names:14} {aid}")
        else:
            print(f"  public   {names:14} {aid}")

    print()
    if bad:
        print(f"{len(bad)} of {len(assets)} HUD assets are NOT visible to other players.")
        print("Every player except the owner sees a broken square for these:\n")
        for names, aid in bad:
            print(f"  {names:14} https://create.roblox.com/dashboard/creations/store/{aid}/configure")
        return 1
    print(f"All {len(assets)} HUD assets are publicly visible. Players will see the art.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
