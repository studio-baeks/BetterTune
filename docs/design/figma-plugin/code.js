// BetterTune Font Restore
// The BetterTune screens are built in Figma through the cloud MCP, which only has Google Fonts,
// so they are typeset with stand-ins. This development plugin, run in the Figma desktop app on a
// Mac with Apple's SF fonts installed (developer.apple.com/fonts: SF Pro, SF Mono), puts the real
// fonts back.
//
// Stand-ins → targets:
//   Inter        → SF Pro Text (below 20 pt) or SF Pro Display (20 pt and up), same weight
//   Roboto Mono  → SF Mono, same weight
// A text layer whose plugin data "bt.font" is set ("SF Pro Text|Semibold", "SF Mono|Medium")
// uses that target instead.
//
// Scope: the selected layers; with nothing selected, every page whose name starts with
// "BetterTune".

const STYLE = {
  "Thin": "Thin", "Extra Light": "Ultralight", "Light": "Light", "Regular": "Regular",
  "Medium": "Medium", "Semi Bold": "Semibold", "SemiBold": "Semibold", "Bold": "Bold",
  "Extra Bold": "Heavy", "Black": "Black",
};

function target(fontName, size, override) {
  if (override) return parseOverride(override);
  const style = STYLE[fontName.style] || fontName.style;
  if (fontName.family === "Inter") return { family: size >= 20 ? "SF Pro Display" : "SF Pro Text", style };
  if (fontName.family === "Roboto Mono") return { family: "SF Mono", style };
  return null;
}

// "SF Pro Text|Semibold", "SF Pro Text Semibold", "SF Pro Text/Semibold" or a JSON
// {"family": …, "style": …} all name the same font.
const FAMILIES = ["SF Pro Display", "SF Pro Rounded", "SF Pro Text", "SF Compact", "SF Mono", "SF Pro"];
function parseOverride(raw) {
  const text = raw.trim();
  if (text.startsWith("{")) {
    try { const j = JSON.parse(text); return { family: j.family, style: STYLE[j.style] || j.style || "Regular" }; } catch (e) {}
  }
  const split = text.split(/[|\/]/).map(s => s.trim());
  if (split.length >= 2) return { family: split[0], style: STYLE[split[1]] || split[1] || "Regular" };
  const family = FAMILIES.find(f => text === f || text.startsWith(f + " "));
  if (!family) return { family: text, style: "Regular" };
  const rest = text.slice(family.length).trim();
  return { family, style: STYLE[rest] || rest || "Regular" };
}

// Newer SF Pro installers ship one variable family "SF Pro" next to (or instead of) Text/Display.
const FALLBACK = { "SF Pro Text": "SF Pro", "SF Pro Display": "SF Pro" };

async function load(font, missing) {
  try { await figma.loadFontAsync(font); return font; } catch (e) {}
  const alt = FALLBACK[font.family];
  if (alt) {
    const other = { family: alt, style: font.style };
    try { await figma.loadFontAsync(other); return other; } catch (e) {}
  }
  missing.add(font.family + " " + font.style);
  return null;
}

(async () => {
  try {
    const texts = [];
    const selection = figma.currentPage.selection;
    if (selection.length) {
      for (const n of selection) {
        if (n.type === "TEXT") texts.push(n);
        else if ("findAllWithCriteria" in n) texts.push(...n.findAllWithCriteria({ types: ["TEXT"] }));
      }
    } else {
      for (const page of figma.root.children) {
        if (!page.name.startsWith("BetterTune")) continue;
        await page.loadAsync();
        texts.push(...page.findAllWithCriteria({ types: ["TEXT"] }));
      }
    }
    if (!texts.length) {
      figma.closePlugin(selection.length ? "No text in the selection" : "No page named BetterTune…");
      return;
    }
    let nodes = 0, ranges = 0;
    const missing = new Set();
    for (const t of texts) {
      const override = t.getPluginData("bt.font") || t.getSharedPluginData("bettertune", "font");
      const segs = t.getStyledTextSegments(["fontName", "fontSize"]);
      if (!override && !segs.some(s => target(s.fontName, s.fontSize, ""))) continue;
      for (const s of segs) await figma.loadFontAsync(s.fontName);
      let touched = false;
      for (const s of segs) {
        const want = target(s.fontName, s.fontSize, override);
        if (!want) continue;
        const font = await load(want, missing);
        if (!font) continue;
        t.setRangeFontName(s.start, s.end, font);
        ranges++; touched = true;
      }
      if (touched) nodes++;
    }
    figma.closePlugin(`BetterTune fonts restored: ${nodes} text layers, ${ranges} ranges` +
      (missing.size ? ` / missing (install from developer.apple.com/fonts): ${[...missing].join(", ")}` : ""));
  } catch (e) {
    figma.closePlugin("Font restore failed: " + e);
  }
})();
