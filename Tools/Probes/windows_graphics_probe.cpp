#include <windows.h>
#include <d3d11.h>

// Self-authored graphics canary: a real Win32 window and D3D11 swap chain.
// A successful CreateDevice alone is insufficient; require 600 Presents.
int main() {
    WNDCLASSW cls = {};
    cls.lpfnWndProc = DefWindowProcW;
    cls.hInstance = GetModuleHandleW(nullptr);
    cls.lpszClassName = L"AirmaiDXD3D11Probe";
    if (!RegisterClassW(&cls)) return 110;
    HWND window = CreateWindowExW(0, cls.lpszClassName, L"AirmaiDX D3D11 Probe",
        WS_POPUP | WS_VISIBLE, 0, 0, 960, 540, nullptr, nullptr, cls.hInstance, nullptr);
    if (!window) return 111;
    DXGI_SWAP_CHAIN_DESC desc = {};
    desc.BufferDesc.Width = 960;
    desc.BufferDesc.Height = 540;
    desc.BufferDesc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.OutputWindow = window;
    desc.Windowed = TRUE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
    ID3D11Device *device = nullptr;
    ID3D11DeviceContext *context = nullptr;
    IDXGISwapChain *chain = nullptr;
    D3D_FEATURE_LEVEL level;
    HRESULT result = D3D11CreateDeviceAndSwapChain(nullptr, D3D_DRIVER_TYPE_HARDWARE,
        nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &desc, &chain, &device, &level, &context);
    if (FAILED(result)) return 112;
    ID3D11Texture2D *buffer = nullptr;
    if (FAILED(chain->GetBuffer(0, __uuidof(ID3D11Texture2D), reinterpret_cast<void **>(&buffer)))) return 113;
    ID3D11RenderTargetView *view = nullptr;
    if (FAILED(device->CreateRenderTargetView(buffer, nullptr, &view))) return 114;
    buffer->Release();
    MSG message;
    for (unsigned frame = 0; frame < 600; ++frame) {
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        const float red[4] = {0.8f, 0.04f, 0.05f, 1.0f};
        const float green[4] = {0.04f, 0.7f, 0.1f, 1.0f};
        const float blue[4] = {0.03f, 0.16f, 0.85f, 1.0f};
        const float *color = ((frame / 60) % 3 == 0) ? red : ((frame / 60) % 3 == 1) ? green : blue;
        context->ClearRenderTargetView(view, color);
        if (FAILED(chain->Present(1, 0))) return 115;
        Sleep(16);
    }
    view->Release();
    chain->Release();
    context->Release();
    device->Release();
    DestroyWindow(window);
    const char marker[] = "AIRMAIDX_D3D11_PROBE_PASS:600\r\n";
    HANDLE file = CreateFileW(L"C:\\airmai-graphics-success.txt", GENERIC_WRITE, FILE_SHARE_READ,
        nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return 116;
    DWORD written = 0;
    BOOL ok = WriteFile(file, marker, sizeof(marker) - 1, &written, nullptr);
    FlushFileBuffers(file);
    CloseHandle(file);
    return ok && written == sizeof(marker) - 1 ? 42 : 117;
}
