import Darwin

/// Classifies the iPhone resolver's IPv4 results. It reports no addresses and
/// does not rewrite DNS, reroute traffic, or open a connection to the service.
enum GameDNSDiagnostics {
    static func classify(_ host: String) -> String {
        guard !host.isEmpty else { return "not-configured" }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var answers: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &answers) == 0, let answers else { return "no-ipv4-answer" }
        defer { freeaddrinfo(answers) }

        var hasSynthetic = false
        var hasOrdinary = false
        var current: UnsafeMutablePointer<addrinfo>? = answers
        while let entry = current {
            let row = entry.pointee
            if row.ai_addrlen >= MemoryLayout<sockaddr_in>.size, let address = row.ai_addr {
                let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                }
                // RFC 2544: many DNS proxies use this benchmark range as a
                // synthetic destination. It is not a publicly routable origin.
                if ip & 0xfffe0000 == 0xc6120000 { hasSynthetic = true }
                else { hasOrdinary = true }
            }
            current = row.ai_next
        }
        switch (hasOrdinary, hasSynthetic) {
        case (true, true): return "mixed-ipv4"
        case (true, false): return "ordinary-ipv4"
        case (false, true): return "benchmark-range-ipv4"
        case (false, false): return "no-ipv4-answer"
        }
    }
}
