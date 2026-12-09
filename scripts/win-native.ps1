# What scripts/ui-steps.ps1 and scripts/ui-e2e.ps1 share, dot-sourced by both: the Win32 calls they drive the app with
# (Native.Win), the messages they send, the control ids of host-win/src/app.h, the text of a window, and the tables of
# shell/generated/ui.json (the sections, the commands of Windows and the words).
Add-Type -AssemblyName System.Drawing, Accessibility
Add-Type -ReferencedAssemblies Accessibility -Namespace Native -Name Win -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindow(string cls, string title);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr hwnd, int id);
[DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hwnd, out RECT rect);
[DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hwnd, out RECT rect);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, System.Text.StringBuilder lParam);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, string lParam);
[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hwnd, uint message, IntPtr wParam, ref RECT lParam);
[DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hwnd, ref POINT point);
public struct POINT { public int X, Y; }
[DllImport("oleacc.dll")] static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint id, ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object obj);
// the names of the items of a control as screen readers get them (MSAA, its client object)
public static string[] AccessibleNames(IntPtr hwnd) {
    Guid iid = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");
    object found;
    if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC, ref iid, out found) != 0) { return new string[0]; }
    var accessible = (Accessibility.IAccessible)found;
    var names = new string[accessible.accChildCount];
    for (int i = 0; i < names.Length; i++) { names[i] = accessible.get_accName(i + 1); }
    return names;
}
// the names and descriptions of the first `count` items of a control (a list view's rows: their first column, then
// the others), all of them with AccessibleItems
public static string[] AccessibleFirst(IntPtr hwnd, int count) {
    Guid iid = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");
    object found;
    if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC, ref iid, out found) != 0) { return new string[0]; }
    var accessible = (Accessibility.IAccessible)found;
    var items = new string[Math.Min(count, accessible.accChildCount)];
    for (int i = 0; i < items.Length; i++) {
        try { items[i] = accessible.get_accName(i + 1) + " " + accessible.get_accDescription(i + 1); } catch (ArgumentException) { items[i] = ""; }
    }
    return items;
}
public static string[] AccessibleItems(IntPtr hwnd) { return AccessibleFirst(hwnd, int.MaxValue); }
[DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hwnd, int index);
// the names of the selected items of a control (MSAA's selection: one child, or an enumeration of several)
public static string[] AccessibleSelection(IntPtr hwnd) {
    Guid iid = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");
    object found;
    if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC, ref iid, out found) != 0) { return new string[0]; }
    var accessible = (Accessibility.IAccessible)found;
    object selection = accessible.accSelection;
    var names = new System.Collections.Generic.List<string>();
    if (selection is int) { names.Add(accessible.get_accName(selection)); }
    var items = selection as System.Runtime.InteropServices.ComTypes.IEnumVARIANT;
    if (items != null) {
        object[] one = new object[1];
        while (items.Next(1, one, IntPtr.Zero) == 0) { names.Add(accessible.get_accName(one[0])); }
    }
    return names.ToArray();
}
// the name of a control as screen readers get it (a field's comes from the label before it)
public static string AccessibleName(IntPtr hwnd) {
    Guid iid = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");
    object found;
    if (AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC, ref iid, out found) != 0) { return ""; }
    return ((Accessibility.IAccessible)found).get_accName(0) ?? "";
}
public delegate bool EnumProc(IntPtr hwnd, IntPtr param);
[DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc proc, IntPtr param);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, System.Text.StringBuilder name, int max);
[DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr hwnd);
[DllImport("user32.dll")] public static extern bool IsChild(IntPtr parent, IntPtr hwnd);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr GetProp(IntPtr hwnd, string name);
[DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr hwnd);
[DllImport("user32.dll")] public static extern uint GetMenuItemID(IntPtr menu, int position);
// a control by its id among all the windows in `parent`, also those in a panel of it
public static IntPtr ItemOf(IntPtr parent, int id) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(parent, (child, param) => {
        if (GetDlgCtrlID(child) == id) { found = child; return false; }
        return true;
    }, IntPtr.Zero);
    return found;
}
[DllImport("user32.dll")] public static extern bool RedrawWindow(IntPtr hwnd, IntPtr rect, IntPtr region, uint flags);
public static string ClassOf(IntPtr hwnd) {
    var name = new System.Text.StringBuilder(64);
    GetClassName(hwnd, name, 64);
    return name.ToString();
}
// the windows under `parent` of a class (every class when it is empty), in order
public static IntPtr[] Children(IntPtr parent, string cls) {
    var found = new System.Collections.Generic.List<IntPtr>();
    EnumChildWindows(parent, (child, param) => {
        if (cls == "" || string.Equals(ClassOf(child), cls, StringComparison.OrdinalIgnoreCase)) { found.Add(child); }
        return true;
    }, IntPtr.Zero);
    return found.ToArray();
}
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr SetProcessDpiAwarenessContext(IntPtr context);
[DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
[DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint process);
public struct RECT { public int Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)] public struct GUITHREADINFO { public int cbSize, flags; public IntPtr active, focus, capture, menuOwner, moveSize, caret; public RECT caretRect; }
[DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint thread, ref GUITHREADINFO info);
// the window with the keyboard focus in the thread of `window`
public static IntPtr FocusOf(IntPtr window) {
    uint pid;
    var info = new GUITHREADINFO { cbSize = Marshal.SizeOf(typeof(GUITHREADINFO)) };
    return GetGUIThreadInfo(GetWindowThreadProcessId(window, out pid), ref info) ? info.focus : IntPtr.Zero;
}
[StructLayout(LayoutKind.Sequential)] struct MouseInput { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
[StructLayout(LayoutKind.Sequential)] struct KeyInput { public ushort vk, scan; public uint flags, time; public IntPtr extra; public uint pad1, pad2; }
[StructLayout(LayoutKind.Explicit)] struct Input { [FieldOffset(0)] public uint type; [FieldOffset(8)] public MouseInput mouse; [FieldOffset(8)] public KeyInput key; }
[DllImport("user32.dll")] static extern uint SendInput(uint count, Input[] inputs, int size);
// the mouse as a user's: moved to (x, y), screen pixels, with the left button pressed (0x0002), let go (0x0004) or neither
static void Mouse(int x, int y, uint button) {
    var input = new Input { type = 0 };
    input.mouse.dx = x * 65535 / (GetSystemMetrics(0) - 1);
    input.mouse.dy = y * 65535 / (GetSystemMetrics(1) - 1);
    input.mouse.flags = button | 0x0001 | 0x8000;
    SendInput(1, new[] { input }, Marshal.SizeOf(typeof(Input)));
    System.Threading.Thread.Sleep(60);
}
public static void Click(int x, int y) {
    foreach (uint button in new uint[] { 0, 0x0002, 0x0004 }) { Mouse(x, y, button); }
}
public static void MoveTo(int x, int y) { Mouse(x, y, 0); }
static void Key(ushort vk, bool up) {
    var input = new Input { type = 1 };
    input.key.vk = vk;
    // the arrows, Home, End, Page Up and Down, Insert and Delete are extended keys: without the flag Shift and the
    // number pad's keys of a Num Lock that is on, Windows lets Shift go for them
    bool extended = (vk >= 0x21 && vk <= 0x28) || vk == 0x2D || vk == 0x2E;
    input.key.flags = (up ? 2u : 0u) | (extended ? 1u : 0u);
    SendInput(1, new[] { input }, Marshal.SizeOf(typeof(Input)));
    System.Threading.Thread.Sleep(40);
}
// a key pressed as a user presses it, with a modifier held unless it is 0 (0x11 Ctrl, 0x12 Alt)
public static void Press(ushort vk, ushort modifier) {
    if (modifier != 0) { Key(modifier, false); }
    Key(vk, false); Key(vk, true);
    if (modifier != 0) { Key(modifier, true); }
}
[DllImport("user32.dll")] public static extern IntPtr GetMenu(IntPtr hwnd);
[DllImport("user32.dll")] public static extern IntPtr GetSubMenu(IntPtr menu, int position);
[DllImport("user32.dll")] public static extern int GetMenuItemCount(IntPtr menu);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetMenuString(IntPtr menu, uint item, System.Text.StringBuilder text, int max, uint flags);
[DllImport("user32.dll")] public static extern uint GetMenuState(IntPtr menu, uint item, uint flags);
'@

$WM_SETTEXT = 0x000C; $WM_GETTEXT = 0x000D; $WM_CLOSE = 0x0010; $WM_KEYDOWN = 0x0100; $WM_KEYUP = 0x0101; $WM_COMMAND = 0x0111
$BM_GETCHECK = 0x00F0
$BM_CLICK = 0x00F5; $CB_SETCURSEL = 0x014E; $CBN_SELCHANGE = 1
$LB_GETTEXT = 0x0189; $LB_GETCOUNT = 0x018B; $LB_GETITEMRECT = 0x0198; $LB_GETCURSEL = 0x0188
$IDC_SECTIONS = 301; $IDC_STATE = 302; $IDC_DETAIL = 303; $IDC_SERVER = 304; $IDC_RAIL_MENU = 305; $IDC_SECTION = 400; $IDC_TITLE = 401
$IDC_RESTART = 410; $IDC_DISCARD = 411; $IDC_BAR_TEXT = 412; $IDC_SESSIONS = 420; $IDC_LOG = 421
# the menu ids of the sections, 2000 and their index in the table (host-win/src/main.cpp)
$SECTION_BASE = 2000

# the words of a window (a control, a drop-down list answers with its chosen item), all of them (a log is long)
function TextOf([IntPtr]$window) {
    # WM_GETTEXTLENGTH
    $length = [int][Native.Win]::SendMessage($window, 0x000E, [IntPtr]::Zero, [IntPtr]::Zero) + 1
    $buffer = New-Object System.Text.StringBuilder ([Math]::Max($length, 1024))
    [void][Native.Win]::SendMessage($window, $WM_GETTEXT, [IntPtr]$buffer.Capacity, $buffer)
    $buffer.ToString()
}

# the tables of the shells: groups, sections (id, title, key, badge), commands per platform, words (snake_case keys)
$ui = Get-Content -Raw -Encoding UTF8 (Join-Path $PSScriptRoot '..\shell\generated\ui.json') | ConvertFrom-Json
