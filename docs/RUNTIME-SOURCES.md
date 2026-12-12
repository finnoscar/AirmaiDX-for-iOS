# Runtime sources for AirmaiDX 0.1.0 (Build 37)

This source snapshot corresponds to the Personal / Airmai Card release
`AirmaiDX-0.1.0-build37-AirmaiCard-SelfSign.ipa`.

SHA-256: `9b42d7f37ef50aa3307bdbeacf26166fe48bf1d8aeab0f3be68166b41cfb5e74`.

The Swift, native bridge, Rust, JavaScript and Windows-side adapter sources
are in [Sources](../Sources), [Resources/JIT](../Resources/JIT) and
[Tools](../Tools). The public snapshot uses neutral signing settings and
synthetic test identifiers. Those edits leave the shipped app logic unchanged.

| Component | Matching base source | Downstream changes |
| --- | --- | --- |
| Madeira | [5fda6a0](https://github.com/willfaust/Madeira/tree/5fda6a0e9543e5de1df010aff35748ab913fd0d9) | [Bridge, Unix runtime and build patches](../runtime/patches/madeira.patch) |
| Wine | [80c859a](https://github.com/willfaust/wine/tree/80c859a76e1073bd41095b1b0abc43135efdd475) | [ARM64EC and network compatibility changes](../runtime/patches/wine.patch) |
| FEX | [1dc6ed4](https://github.com/willfaust/FEX/tree/1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a) | Uses the pinned fork and its submodules |
| DXMT | [1f617cd](https://github.com/willfaust/dxmt/tree/1f617cd5bbe7a71bc0ad9083589cb44c747cdc9b) | [Rendering and buffer changes](../runtime/patches/dxmt.patch) |
| StikJIT | [2.0.1](https://github.com/StikDebug/StikJIT/tree/2.0.1) | See [build instructions](../LICENSE-NOTICE.md) and the [idevice patch](../Tools/idevice-rsd-lifetime.patch) |
| Legacy x64 runtime modules | [Wine 11.0](https://github.com/wine-mirror/wine/tree/wine-11.0), from the [Wine Stable 11.0_1 package](https://github.com/Gcenx/macOS_Wine_builds/releases/tag/11.0_1) | [Input hashes and export alias script](../Tools/prepare_legacy_wine_crt.py) |
| FFmpeg and TLS dependencies | Versions and source locations in the patched Madeira build scripts | See the Madeira patch and pinned upstream source |

The external revisions and patches are machine-readable in
[runtime/source-pins.json](../runtime/source-pins.json). License texts are in
[Resources/Licenses](../Resources/Licenses). See the
[component notices](../LICENSE-NOTICE.md) and [build guide](BUILDING.md).
