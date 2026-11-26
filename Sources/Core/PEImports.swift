import Foundation

/// Bounded PE32+ import-table reader. Invalid or incomplete images do not
/// qualify for compatibility profiles. No DLL code is executed by inspection.
struct PEImports {
    let data: Data
    init(_ data: Data) { self.data = data }

    func contains(symbol: String, library: String) -> Bool {
        func number(_ offset: Int, _ width: Int) -> UInt64? {
            guard offset >= 0, width <= 8, offset <= data.count - width else { return nil }
            return (0..<width).reduce(0) { $0 | UInt64(data[offset + $1]) << ($1 * 8) }
        }
        guard number(0, 2) == 0x5a4d, let peValue = number(0x3c, 4) else { return false }
        let pe = Int(peValue), optional = pe + 24
        guard number(pe, 4) == 0x4550, number(pe + 4, 2) == 0x8664,
              number(optional, 2) == 0x20b, let count = number(pe + 6, 2), count <= 96,
              let optionalSize = number(pe + 20, 2), optionalSize >= 128,
              let imports = number(optional + 120, 4), imports != 0,
              let importSize = number(optional + 124, 4), importSize >= 20 else { return false }
        let sections = optional + Int(optionalSize)
        func offset(_ rva: UInt64, width: Int) -> Int? {
            for i in 0..<Int(count) {
                let section = sections + i * 40
                guard let address = number(section + 12, 4), let size = number(section + 16, 4),
                      let raw = number(section + 20, 4) else { return nil }
                if rva >= address, rva - address < size, UInt64(width) <= size - (rva - address) {
                    let result = raw + rva - address
                    if result <= UInt64(data.count), UInt64(width) <= UInt64(data.count) - result { return Int(result) }
                }
            }
            return nil
        }
        func text(_ rva: UInt64) -> String? {
            guard let start = offset(rva, width: 1) else { return nil }
            var bytes: [UInt8] = []
            for i in 0..<256 {
                guard let p = offset(rva + UInt64(i), width: 1), p == start + i else { return nil }
                if data[p] == 0 { return String(bytes: bytes, encoding: .ascii) }
                bytes.append(data[p])
            }
            return nil
        }
        for index in 0..<min(Int(importSize / 20), 4096) {
            guard let descriptor = offset(imports + UInt64(index * 20), width: 20),
                  let original = number(descriptor, 4), let name = number(descriptor + 12, 4),
                  let first = number(descriptor + 16, 4) else { return false }
            if original == 0 && name == 0 && first == 0 { break }
            guard text(name)?.lowercased() == library.lowercased() else { continue }
            let table = original != 0 ? original : first
            for i in 0..<65536 {
                guard let thunk = offset(table + UInt64(i * 8), width: 8), let entry = number(thunk, 8) else { return false }
                if entry == 0 { break }
                if entry <= UInt32.max, text(entry + 2) == symbol { return true }
            }
        }
        return false
    }
}
