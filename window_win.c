// Win32 helpers for the GUI: administrator prompt, working folder and a fixed
// window size (pkg/ui only has a minimum).
#include <stdint.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <wchar.h>
#include <windows.h>
#include <shellapi.h>

static WNDPROC g_prev_proc;

static LRESULT CALLBACK fixed_size_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    // The host toggles borderless full screen on F11.
    if ((msg == WM_KEYDOWN || msg == WM_KEYUP) && wp == VK_F11) return 0;
    if (msg == WM_SYSCOMMAND && (wp & 0xFFF0u) == SC_MAXIMIZE) return 0;
    return CallWindowProcW(g_prev_proc, hwnd, msg, wp, lp);
}

static BOOL CALLBACK find_main_window(HWND hwnd, LPARAM out) {
    if (!IsWindowVisible(hwnd) || GetWindow(hwnd, GW_OWNER) != NULL) return TRUE;
    if (((DWORD)GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_THICKFRAME) == 0) return TRUE;
    *(HWND *)out = hwnd;
    return FALSE;
}

// Size the window to w_pt x h_pt logical points, at most the screen's work area.
// The first call also locks it: no resize border, no maximize.
uint64_t tunic_fix_window_size(uint32_t w_pt, uint32_t h_pt) {
    static HWND hwnd;
    if (!hwnd) {
        EnumThreadWindows(GetCurrentThreadId(), find_main_window, (LPARAM)&hwnd);
        if (!hwnd) return 0;
        g_prev_proc = (WNDPROC)GetWindowLongPtrW(hwnd, GWLP_WNDPROC);
        SetWindowLongPtrW(hwnd, GWLP_WNDPROC, (LONG_PTR)fixed_size_proc);
        SetWindowLongPtrW(hwnd, GWL_STYLE,
                          GetWindowLongPtrW(hwnd, GWL_STYLE) & ~(LONG_PTR)(WS_THICKFRAME | WS_MAXIMIZEBOX));
    }
    if (!IsWindow(hwnd) || IsIconic(hwnd)) return 0;
    UINT dpi = GetDpiForWindow(hwnd);
    if (dpi < 48u) dpi = 96u;
    RECT rc = { 0, 0, MulDiv((int)w_pt, (int)dpi, 96), MulDiv((int)h_pt, (int)dpi, 96) };
    (void)AdjustWindowRectExForDpi(&rc, (DWORD)GetWindowLongPtrW(hwnd, GWL_STYLE), FALSE,
                                   (DWORD)GetWindowLongPtrW(hwnd, GWL_EXSTYLE), dpi);
    LONG w = rc.right - rc.left, h = rc.bottom - rc.top;
    MONITORINFO mi = { .cbSize = sizeof(mi) };
    if (GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi)) {
        LONG room = mi.rcWork.bottom - mi.rcWork.top;
        if (h > room) h = room;
    }
    SetWindowPos(hwnd, NULL, 0, 0, w, h, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    return 1;
}

// "Run as administrator" starts in System32; the templates in files\ and the
// iso\ folder sit next to the exe.
uint64_t tunic_enter_exe_dir(void) {
    static wchar_t path[32768];
    DWORD n = GetModuleFileNameW(NULL, path, 32768);
    if (n == 0 || n >= 32768) return 0;
    wchar_t *slash = wcsrchr(path, L'\\');
    if (!slash) return 0;
    slash[1] = 0;
    return SetCurrentDirectoryW(path) ? 1 : 0;
}

static int is_elevated(void) {
    HANDLE token = NULL;
    TOKEN_ELEVATION elevation = { 0 };
    DWORD size = 0;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return 0;
    BOOL ok = GetTokenInformation(token, TokenElevation, &elevation, sizeof(elevation), &size);
    CloseHandle(token);
    return ok && elevation.TokenIsElevated;
}

// Restart as administrator through the UAC prompt. Returns 1 when this process
// should exit: the elevated copy took over, or the user said no.
// --no-elevate keeps the copy from asking again if UAC did not elevate it.
uint64_t tunic_relaunch_as_admin(void) {
    static wchar_t path[32768];
    if (is_elevated()) return 0;
    DWORD n = GetModuleFileNameW(NULL, path, 32768);
    if (n == 0 || n >= 32768) return 0;
    SHELLEXECUTEINFOW info = { 0 };
    info.cbSize = sizeof(info);
    info.fMask = SEE_MASK_NOASYNC;
    info.lpVerb = L"runas";
    info.lpFile = path;
    info.lpParameters = L"--no-elevate";
    info.nShow = SW_SHOWNORMAL;
    if (ShellExecuteExW(&info)) return 1;
    return GetLastError() == ERROR_CANCELLED ? 1 : 0;
}
#else
uint64_t tunic_relaunch_as_admin(void) { return 0; }

uint64_t tunic_enter_exe_dir(void) { return 0; }

uint64_t tunic_fix_window_size(uint32_t w_pt, uint32_t h_pt) {
    (void)w_pt;
    (void)h_pt;
    return 0;
}
#endif
