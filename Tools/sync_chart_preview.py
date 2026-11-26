#!/usr/bin/env python3
"""Reuse the Mac MA2 adapter and the Editor's actual iOS parser/player/renderer.

Only module names, cache namespace and the writer's token-override adapter differ.
No timing, geometry, slide parsing or rendering algorithms are forked here.
"""
from pathlib import Path
import hashlib
import importlib.util
import shutil
import json

ROOT = Path(__file__).resolve().parents[1]
MAC = ROOT.parent / 'airmaidx'


def write(source, destination, transform=lambda text: text):
    data = source.read_bytes()
    text = '// Shared source: ' + str(source.relative_to(ROOT.parent)) + '\n'
    text += '// SHA256: ' + hashlib.sha256(data).hexdigest() + '\n'
    text += transform(data.decode('utf-8-sig'))
    destination.parent.mkdir(parents=True, exist_ok=True)
    if not destination.exists() or destination.read_text() != text:
        destination.write_text(text)


def sync():
    spec = importlib.util.spec_from_file_location('mac_preview', MAC / 'Tools/sync_editor_preview.py')
    mac = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mac)
    for source, name in mac.project_sources():
        transform = lambda text: text
        if name in ('SimaiWriter.swift', 'MaidataFields.swift', 'EditorPlaybackMedia.swift'):
            transform = lambda text, name=name: mac.adapt(name, text)
        elif name == 'SimaiChartRenderer.swift':
            # Preview is optional in this app. Release its idle audio graph when
            # leaving the sheet, before the Windows game claims the audio route.
            transform = lambda text: mac.replace_once(text, '    func playHit(volume: Double) {', '''    func suspendPreviewAudio() {
        playbackQueue.async { [weak self] in
            guard let self else { return }
            self.players.forEach { $0.stop() }
            self.engine.stop()
        }
    }

    func playHit(volume: Double) {''')
        write(source, ROOT / 'Sources/EditorPreview' / name, transform)
    write(MAC / 'Sources/AirmaiEditorPreview/MA2EditorAdapter.swift',
          ROOT / 'Sources/EditorPreview/MA2EditorAdapter.swift',
          lambda t: t.replace('import AirmaiCore', 'import AirmaiDXRuntimeCore')
                     .replace('AirmaiError', 'MusicLibraryError'))
    def chart(text):
        text = text.replace('AirmaiError', 'MusicLibraryError').replace('L10n.', 'MusicText.')
        # Some shipped 1.03 charts encode a measure boundary as (bar, RESOLUTION)
        # rather than (bar + 1, 0). Both have the same absolute tick in the game.
        text = text.replace('Double(offset) < resolution', 'Double(offset) <= resolution')
        text = text.replace('        let rows = text.trimmingCharacters',
                            '        guard text.utf8.count <= 8 * 1024 * 1024 else { throw MusicLibraryError.message("谱面文件过大。") }\n        let rows = text.trimmingCharacters')
        text = text.replace('        for row in rows {\n',
                            '        for row in rows {\n            guard notes.count + slides.count <= 100_000 else { throw MusicLibraryError.message("谱面音符过多。") }\n')
        text = text.replace('        // Connected sections belong',
                            '        guard duration <= 3600 else { throw MusicLibraryError.message("谱面时长超过一小时，无法预览。") }\n        // Connected sections belong')
        return text
    write(MAC / 'Sources/AirmaiCore/MA2Chart.swift', ROOT / 'Sources/Core/MA2Chart.swift', chart)
    def library(text):
        text = text.replace('public static func catalog(package: URL) throws -> MusicCatalog',
                            'public static func catalog(package: URL, contentRoot: URL? = nil, optionDirectory: URL? = nil) throws -> MusicCatalog')
        start = text.index('        let roots = [')
        end = text.index('\n        // Index assets once.', start)
        text = text[:start] + '''        let boundary = (contentRoot ?? package).standardizedFileURL.resolvingSymlinksInPath()
        guard package == boundary || package.path.hasPrefix(boundary.path + "/") else { throw HDDLaunchError.unsafePath }
        var sources: [(name: String, url: URL)] = []
        let roots: [URL] = [package.appendingPathComponent("Sinmai_Data/StreamingAssets")]
            + (optionDirectory.map { [$0] } ?? [package.appendingPathComponent("option"), package.appendingPathComponent("options")])
        var seen: Set<String> = []
        for folder in roots {
            for asset in folders(in: folder, under: boundary) where seen.insert(asset.standardizedFileURL.path).inserted {
                let origin = folder.lastPathComponent == "StreamingAssets" ? asset.lastPathComponent : folder.lastPathComponent + "/" + asset.lastPathComponent
                sources.append((origin, asset))
            }
        }
''' + text[end:]
        # Only the scanner needs the larger managed-HDD boundary. Chart file
        # paths remain confined to each individual song directory.
        start, end = text.index('    public static func catalog'), text.index('    public static func read(')
        text = text[:start] + text[start:end].replace('under: package', 'under: boundary') + text[end:]
        # The iOS adapter validates, rejects DTDs and enforces size/depth limits
        # before XMLParser runs. Do not parse the unbounded source a second time.
        start = text.index('        let parser = XMLParser(data: data)', text.index('private static func parseDocument'))
        end = text.index('        let document = try XMLDocument', start)
        text = text[:start] + text[end:]
        text = text.replace('XMLDocument', 'MusicXMLDocument').replace('XMLElement', 'MusicXMLElement') \
                   .replace('AirmaiError', 'MusicLibraryError').replace('L10n.', 'MusicText.')
        text = text.replace('Data(contentsOf: xml)', 'limitedXML(at: xml)').replace('Data(contentsOf: url)', 'limitedXML(at: url)')
        text = text.replace('problems.append("Music.xml 没有难度条目。")', 'problems.append(MusicText.text("Music.xml 没有难度条目。"))')
        text = text.replace('"编号在多个位置出现（\\(locations)），编辑前请确认资源包。"',
                            'MusicText.format("编号在多个位置出现（%@），编辑前请确认资源包。", locations)')
        text = text.replace('"缺少可读取的 \\(chart.name)\\(side.map { " " + $0 } ?? "") 谱面。"',
                            'MusicText.format("缺少可读取的 %@ 谱面。", chart.name + (side.map { " " + $0 } ?? ""))')
        text = text.replace('            let originalLevel = value(node, "level")', '''            if chart.path != value(node, "file/path") {
                guard chartURL(chart, in: URL(fileURLWithPath: item.xmlPath).deletingLastPathComponent()) != nil else {
                    throw MusicLibraryError.message("曲目资料指定的 MA2 路径无效。")
                }
                try put("file/path", chart.path, in: node)
            }
            let originalLevel = value(node, "level")''')
        helper = '''    private static func limitedXML(at url: URL) throws -> Data {
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) <= 8 * 1024 * 1024 else {
            throw MusicLibraryError.message("曲目资料过大或编码无效。")
        }
        return try Data(contentsOf: url)
    }

'''
        return text.replace('    private static func parseDocument', helper + '    private static func parseDocument')
    write(MAC / 'Sources/AirmaiCore/MusicLibrary.swift', ROOT / 'Sources/Core/MusicLibrary.swift', library)
    assets = ROOT / 'Resources/PreviewAssets.xcassets'
    assets.mkdir(parents=True, exist_ok=True)
    contents = json.dumps({'info': {'author': 'xcode', 'version': 1}})
    if not (assets / 'Contents.json').exists() or (assets / 'Contents.json').read_text() != contents:
        (assets / 'Contents.json').write_text(contents)
    shutil.copytree(ROOT.parent / 'airmai-editor/AirmaiEditor/Resources/Assets.xcassets/SimaiAnswer.dataset',
                    assets / 'SimaiAnswer.dataset', dirs_exist_ok=True)


if __name__ == '__main__':
    sync()
