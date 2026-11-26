// AirmaiDX local StikJIT protocol. Prepare pages on the phone, never over LLDB.
// Same debugger RX / per-page preparation mechanism used by Henge and StikJIT.
function leRead(hex) {
    if (!/^[0-9a-f]{16}$/i.test(hex)) throw new Error('Missing 64-bit register');
    return BigInt('0x' + hex.match(/../g).reverse().join(''));
}
function leWrite(value) {
    return value.toString(16).padStart(16, '0').match(/../g).reverse().join('');
}
function ok(packet) {
    const response = send_command(packet);
    if (response !== 'OK') throw new Error('JIT debugger request failed: ' + packet.split('=')[0]);
}
function reg(stop, name) {
    const match = new RegExp('(?:^|;)' + name + ':([0-9a-f]{16});', 'i').exec(stop);
    if (!match) throw new Error('JIT register absent: ' + name);
    return leRead(match[1]);
}
let attached = false;
try {
    const response = send_command('vAttach;' + get_pid().toString(16));
    if (!response || response[0] !== 'T') throw new Error('Cannot attach local debugger');
    attached = true;
    for (;;) {
        const stop = send_command('c');
        const thread = /thread:([0-9a-f]+);/i.exec(stop || '');
        if (!thread) throw new Error('Local debugger lost target');
        const pc = reg(stop, '20');
        const instruction = send_command('m' + pc.toString(16) + ',4');
        if (instruction.toLowerCase() !== 'a0013ed4') throw new Error('Unexpected stop during JIT preparation');
        const command = reg(stop, '10');
        ok('P20=' + leWrite(pc + 4n) + ';thread:' + thread[1] + ';');
        if (command === 0n) break;
        if (command !== 1n) throw new Error('Unsupported JIT command');
        const size = reg(stop, '01');
        if (size < 67108864n || size > 1073741824n || size % 16384n !== 0n) throw new Error('Invalid JIT pool size');
        const allocation = send_command('_M' + size.toString(16) + ',rx');
        if (!/^[0-9a-f]+$/i.test(allocation || '')) throw new Error('Cannot allocate RX pool');
        const address = BigInt('0x' + allocation);
        if (!address) throw new Error('Empty RX pool');
        // StikJIT native implementation touches one byte per 16 KiB page.
        const prepared = prepare_memory_region(address, size);
        if (prepared === false || (typeof prepared === 'string' && /^E/.test(prepared))) {
            throw new Error('Cannot prepare RX pages');
        }
        ok('P0=' + leWrite(address) + ';thread:' + thread[1] + ';');
        log('[AirmaiJIT] RX pages prepared locally');
    }
} finally {
    if (attached) send_command('D');
}
