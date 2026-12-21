#!/usr/bin/env python3
"""Copia literalmente los prompts (cadenas \"\"\" de Swift) a src/services/prompts_gen.zig.

Las interpolaciones \\(expr) quedan como {{expr}} para sustituirlas en Zig.
Uso: python3 tools/swift_prompts.py <carpeta Sumaki/Services> <salida.zig>
"""
import re, sys, os

src_dir, out = sys.argv[1], sys.argv[2]
WANTED = {
    "Script/PromptLibrary.swift": ["defaultSystemPrompt", "effectsGuide", "effectsFormatRule", "outputFormat"],
    "Script/ScriptGenerator.swift": ["latinAmericanRule"],
    "Script/ScriptTranslator.swift": ["headerSystem", "systemPrompt"],
    "Script/MetadataGenerator.swift": ["systemPrompt"],
    "SoundLayer/SoundLayerPlanner.swift": ["systemPrompt", "pauseRulesDirected", "pauseRulesFixed"],
    "SoundLayer/SoundPipeline.swift": ["bibleSystem", "formatReminder", "reviewerSystem", "mixerSystem", "promptWriterSystem"],
}


def literal_after(lines, start):
    """Primera cadena multilínea a partir de la línea `start`. Devuelve (texto, línea final)."""
    i = start
    while '"""' not in lines[i]:
        i += 1
    body = []
    i += 1
    depth = 0
    while True:
        line = lines[i]
        stripped = line.strip()
        if stripped.startswith('"""') and depth == 0:
            indent = len(line) - len(line.lstrip(" "))
            break
        # Cadenas anidadas dentro de \( … ): se conservan tal cual.
        if '\\(' in line and line.rstrip().endswith('"""'):
            depth += 1
        elif depth > 0 and stripped.startswith('"""'):
            depth -= 1
        body.append(line)
        i += 1
    text = []
    for l in body:
        text.append(l[indent:] if l.strip() else "")
    return "\n".join(text), i


def unescape(s):
    s = re.sub(r'\\\((.*?)\)(?=[^)]*?(?:$|[\s.,:;"\]»…—]))', lambda m: "{{" + m.group(1) + "}}", s)
    s = s.replace('\\"', '"').replace("\\\\", "\\")
    s = re.sub(r"\\\n", "", s)
    return s


EXTRA = []


def fix_conditionals(name, text):
    """Las partes condicionales (según si la IA dirige las pausas) pasan a {{pauses}} + dos constantes."""
    if name == "SoundLayerPlanner_systemPrompt":
        return text.replace("\\(directsPauses ? pauseRulesDirected : pauseRulesFixed)", "{{pauses}}")
    if name == "SoundPipeline_reviewerSystem":
        start = text.index("\\(directsPauses ? \"\"\"")
        end = text.index("existentes.\")") + len("existentes.\")")
        frag = text[start:end]
        directed = frag.split("\n", 1)[1].rsplit("\n", 1)[0]
        EXTRA.append(("SoundPipeline_reviewerPausesDirected", directed))
        EXTRA.append(("SoundPipeline_reviewerPausesFixed", '6. No cambies las pausas: deja "pausas": []. Rellena bien las pausas existentes.'))
        return text[:start] + "{{pauses}}" + text[end:]
    if name == "SoundPipeline_mixerSystem":
        start = text.index("\\(directsPauses ? ")
        end = text.index("[].\")") + len("[].\")")
        EXTRA.append(("SoundPipeline_mixerPausesDirected", "- Puedes ajustar un poco la duración de las pausas de acción para que la acción quepa entera (sin alargarlas de más). No crees pausas nuevas ni las muevas."))
        EXTRA.append(("SoundPipeline_mixerPausesFixed", '- No cambies las pausas: deja "pausas": [].'))
        return text[:start] + "{{pauses}}" + text[end:]
    return text


def zig_multiline(name, text):
    lines = text.split("\n")
    out = [f"pub const {name} ="]
    for l in lines:
        out.append("    \\\\" + l)
    out.append(";")
    return "\n".join(out)


parts = ["//! GENERADO por tools/swift_prompts.py a partir de la app Swift: no editar a mano.\n"]
for rel, names in WANTED.items():
    path = os.path.join(src_dir, rel)
    lines = open(path).read().split("\n")
    prefix = os.path.splitext(os.path.basename(rel))[0]
    for name in names:
        idx = next(i for i, l in enumerate(lines)
                   if re.search(rf"(static let|static func|private static let|private static func) {name}\b", l))
        text, _ = literal_after(lines, idx)
        text = fix_conditionals(f"{prefix}_{name}", text)
        parts.append(zig_multiline(f"{prefix}_{name}", unescape(text)))
for name, text in EXTRA:
    parts.append(zig_multiline(name, text))
open(out, "w").write("\n\n".join(parts) + "\n")
print("ok", out)
