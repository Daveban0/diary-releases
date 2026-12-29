# Run only on a disposable GitHub-hosted Windows VM, never on an owner's PC.
# This tests the exact release candidate without disabling Windows protection,
# using real UI Automation to invoke the installer and local app controls.
param(
    [Parameter(Mandatory=$true)][string]$Setup,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedSha256,
    [Parameter(Mandatory=$true)][ValidateSet('x64','arm64')][string]$Architecture,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$ExpectedExeSha256,
    [Parameter(Mandatory=$true)][string]$PreviousSetup,
    [Parameter(Mandatory=$true)][ValidatePattern('^[0-9a-fA-F]{64}$')][string]$PreviousExeSha256
)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows') { throw 'Disposable GitHub Windows runner required.' }
$cpuArchitecture = @(Get-CimInstance Win32_Processor | Select-Object -ExpandProperty Architecture)
$expectedArchitecture = if ($Architecture -eq 'x64') { 9 } else { 12 }
if ($cpuArchitecture.Count -eq 0 -or @($cpuArchitecture | Where-Object { $_ -ne $expectedArchitecture }).Count -ne 0) { throw 'Wrong native runner architecture.' }
Write-Host "Native Windows CPU architecture verified: $Architecture"
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $Setup).Hash.ToLowerInvariant() -ne $ExpectedSha256.ToLowerInvariant()) { throw 'Installer SHA256 mismatch.' }

# Exact published beta.1; does not trust a candidate-supplied prior hash.
$previousDigest = if ($Architecture -eq 'x64') {'3db05a81091e9d2ea94163fbb044c7bb26ce283db4879209b7c75615be2d8bde'} else {'a58bd5899e0e8771c439eb46066fb4697e03dbe8684b1fa86c0501611c202831'}
if ((Get-FileHash -Algorithm SHA256 -LiteralPath $PreviousSetup).Hash.ToLowerInvariant() -ne $previousDigest) { throw 'Published beta.1 installer digest mismatch.' }
$installRoot = Join-Path $env:LOCALAPPDATA 'Programs\DiaryDesktop'
$dataRoot = Join-Path $env:LOCALAPPDATA 'DiaryDesktop'
$appPath = Join-Path $installRoot 'app\Diary.exe'
$uninstallPath = Join-Path $installRoot 'Uninstall.exe'
$reg = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\DiaryDesktop'
if ((Test-Path $installRoot) -or (Test-Path $dataRoot) -or (Test-Path $reg)) { throw 'Machine is not clean; no changes made.' }
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DiaryNativeKeys {
    [StructLayout(LayoutKind.Sequential)]
    public struct KEYBDINPUT { public ushort vk, scan; public uint flags, time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Sequential)]
    public struct MOUSEINPUT { public int dx,dy; public uint data,flags,time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Explicit)]
    public struct DATA { [FieldOffset(0)] public KEYBDINPUT key; [FieldOffset(0)] public MOUSEINPUT mouse; }
    [StructLayout(LayoutKind.Sequential)]
    public struct INPUT { public uint type; public DATA data; }
    [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint count, INPUT[] inputs, int size);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X,Y; }
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd,uint flag);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
    public static void ClickVerified(int x,int y,uint expected) {
      var p=new POINT{X=x,Y=y}; uint pid;
      var hwnd=GetAncestor(WindowFromPoint(p),2);
      GetWindowThreadProcessId(hwnd,out pid);
      if(pid!=expected) throw new InvalidOperationException("Clickable point not owned by Diary. No input sent.");
      if(!SetCursorPos(x,y)) throw new InvalidOperationException("Cannot move cursor to verified Diary point.");
      var down=new INPUT(); down.type=0; down.data.mouse.flags=2;
      var up=new INPUT(); up.type=0; up.data.mouse.flags=4;
      if(SendInput(2,new[]{down,up},Marshal.SizeOf<INPUT>())!=2) throw new InvalidOperationException("Native mouse click failed.");
    }
    static INPUT Key(ushort vk, bool up) { var item=new INPUT(); item.type=1; item.data.key.vk=vk; item.data.key.flags=up?2u:0u; if(vk==0x25) item.data.key.flags|=1; return item; }
    public static uint ForegroundProcess() { uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid); return pid; }
    public static void Chord(ushort modifier, ushort key) {
      INPUT[] events=modifier==0?new[]{Key(key,false),Key(key,true)}:new[]{Key(modifier,false),Key(key,false),Key(key,true),Key(modifier,true)};
      uint sent=SendInput((uint)events.Length,events,Marshal.SizeOf<INPUT>());
      if(sent!=events.Length) {
        if(modifier!=0) SendInput(1,new[]{Key(modifier,true)},Marshal.SizeOf<INPUT>());
        throw new InvalidOperationException("SendInput sent "+sent+" of "+events.Length+" events; win32 error "+Marshal.GetLastWin32Error());
      }
    }
}
'@
function Send-DiaryKeys([int]$ProcessId,[int]$Modifier,[int]$Key) {
    $foreground=[DiaryNativeKeys]::ForegroundProcess()
    if ($foreground -ne $ProcessId) {throw "Native key target is not foreground: expected PID $ProcessId; actual $foreground"}
    [DiaryNativeKeys]::Chord([uint16]$Modifier,[uint16]$Key)
}
$ct = [System.Windows.Automation.ControlType]
$scope = [System.Windows.Automation.TreeScope]
$ae = [System.Windows.Automation.AutomationElement]
$buttonCondition = [System.Windows.Automation.OrCondition]::new(
    [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Button),
    [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::TabItem)
)
$textCondition = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::Text)
$invoke = [System.Windows.Automation.InvokePattern]::Pattern

function Wait-For([scriptblock]$Predicate,[int]$Seconds,[string]$Label) {
    $until=[DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        try { if (& $Predicate) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 350
    } while ([DateTime]::UtcNow -lt $until)
    throw "Timed out: $Label"
}
function Get-DiaryWindows {
    @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition) |
      Where-Object { $_.Current.Name -match '^Дневник(?:\s|$)' -or $_.Current.Name -match '^(?:Установка|Удаление)\s+Дневник(?:а)?(?:\s|$)' })
}
function Invoke-KnownButton($Window,[string]$Match) {
    $candidates=@($Window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition) | Where-Object { $_.Current.IsEnabled -and -not $_.Current.IsOffscreen -and $_.Current.Name -match $Match })
    if ($candidates.Count -ne 1) { return $false }
    $target=$candidates[0]
    $controlName=$target.Current.Name
    $pattern=$null
    if ($target.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern,[ref]$pattern)) {
        $pattern.Invoke()
    } elseif ($target.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$pattern)) {
        $pattern.Select()
    } else {
        return $false
    }
    Write-Host "UI invoked: $controlName"
    return $true
}
function Invoke-Wizard([string]$Path,[string]$Mode) {
    Write-Host "Starting native $Mode wizard."
    $proc=Start-Process -FilePath $Path -PassThru
    $until=[DateTime]::UtcNow.AddMinutes(5)
    $seenWindow=$false; $last=0; $step=0; $previousUi=''
    do {
        $wins=@(Get-DiaryWindows)
        if ($wins.Count) {$seenWindow=$true}
        if ($step -lt 25 -and ([DateTime]::UtcNow.Ticks-$last) -gt [TimeSpan]::TicksPerSecond) {
            foreach ($w in $wins) {
                $t=@($w.FindAll([System.Windows.Automation.TreeScope]::Descendants,$textCondition)|ForEach-Object{$_.Current.Name}) -join ' '
                $ui=$w.Current.Name+' | '+$t
                if ($ui -ne $previousUi) { Write-Host "Installer UI: $($ui.Substring(0,[Math]::Min($ui.Length,300)))"; $previousUi=$ui }
                if ($t -match 'Эта сборка предназначена только|Установка не завершена|Не удалось переместить прежнюю версию|Не найдена метка установленной программы|Неожиданная папка удаления|не удалось зарегистрировать приложение|Некоторые файлы программы заняты|В папке программы есть неизвестные файлы') { throw "Installer reported failure ($Mode): $t" }
                if ($Mode -eq 'upgrade' -and $t -match 'Дневник уже установлен.*Закройте') {
                    if (Invoke-KnownButton $w '^&?(Да|Yes)$') {$last=[DateTime]::UtcNow.Ticks; $step++;break}
                }
                if (Invoke-KnownButton $w '^&?(Далее(?:\s*>+)?|Next(?:\s*>+)?)$') {$last=[DateTime]::UtcNow.Ticks;$step++;break}
                if ($Mode -ne 'uninstall' -and (Invoke-KnownButton $w '^&?(Установить|Install)$')) {$last=[DateTime]::UtcNow.Ticks;$step++;break}
                if ($Mode -eq 'uninstall' -and (Invoke-KnownButton $w '^&?(Удалить|Uninstall)$')) {$last=[DateTime]::UtcNow.Ticks;$step++;break}
                if (Invoke-KnownButton $w '^(Готово|Завершить|Finish|Закрыть)$') {$last=[DateTime]::UtcNow.Ticks;$step++;break}
                if ($Mode -eq 'uninstall' -and $t -match 'Программа удалена.*данные сохранены') {
                    if (Invoke-KnownButton $w '^(OK|ОК)$') {$last=[DateTime]::UtcNow.Ticks;$step++;break}
                }
            }
        }
        $proc.Refresh()
        if ($seenWindow -and $proc.HasExited -and @($wins).Count -eq 0) { break }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $until)
    if (-not $seenWindow -or -not $proc.HasExited -or @((Get-DiaryWindows)).Count -ne 0) {
        foreach ($w in @(Get-DiaryWindows)) {
            Write-Host "QA diagnostic window: $($w.Current.Name)"
            $w.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition) | ForEach-Object { Write-Host "  control: $($_.Current.Name), enabled=$($_.Current.IsEnabled)" }
        }
        throw "Installer UI incomplete ($Mode)"
    }
    if ($proc.ExitCode -ne 0) { throw "Installer exit code $($proc.ExitCode) ($Mode)" }
}
function Check-Installed([string]$Version,[string]$ExeDigest) {
    if (-not (Test-Path -LiteralPath $appPath -PathType Leaf) -or -not (Test-Path -LiteralPath $uninstallPath -PathType Leaf) -or -not (Test-Path $reg)) { throw 'Missing installed program or uninstall registration.' }
    if ((Get-FileHash -LiteralPath $appPath -Algorithm SHA256).Hash.ToLowerInvariant() -ne $ExeDigest.ToLowerInvariant()) { throw 'Installed EXE changed.' }
    if ((Test-Path (Join-Path $installRoot 'app.old')) -or (Test-Path (Join-Path $installRoot 'app.new'))) { throw 'Installer left stage/rollback directories on a clean runner.' }
    $meta=Get-ItemProperty -LiteralPath $reg
    if ($meta.DisplayVersion -ne $Version) { throw 'Unexpected installed version.' }
    $manifest=Get-Content -Raw -LiteralPath (Join-Path $installRoot 'app\BUILD-MANIFEST.json')|ConvertFrom-Json
    if ($manifest.platform -ne "win32-$Architecture" -or $manifest.fixture -or $manifest.appVersion -ne $Version) { throw 'Incorrect installed architecture or fixture.' }
    foreach ($entry in $manifest.assets.PSObject.Properties) {
        $name=[string]$entry.Name
        if ($name -match '(^|/)\.\.(/|$)' -or $name -match '^[\/]' -or $name -match ':') { throw 'Unexpected asset path.' }
        $p=Join-Path $installRoot ("app\resources\app\web\"+$name.Replace('/','\'))
        if ((Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() -ne [string]$entry.Value) { throw "Asset integrity mismatch: $name" }
    }
    $shortcut=Join-Path ([Environment]::GetFolderPath('Programs')) 'Дневник\Дневник.lnk'
    if (-not (Test-Path -LiteralPath $shortcut)) { throw 'Missing Start menu shortcut.' }
    $shortcutReader=New-Object -ComObject WScript.Shell
    $target=[string]$shortcutReader.CreateShortcut($shortcut).TargetPath
    # Compare resolved file paths, not raw COM path spelling. Log both values
    # before failure so an actual invalid shortcut is distinguishable from a
    # path representation mismatch. No target is accepted merely by filename.
    Write-Host "Start menu shortcut target: [$target]; expected: [$appPath]"
    if (-not [string]::IsNullOrWhiteSpace($target)) {
        $target=[Environment]::ExpandEnvironmentVariables($target)
        if (-not [IO.Path]::IsPathFullyQualified($target) -or -not (Test-Path -LiteralPath $target -PathType Leaf)) { throw 'Start menu shortcut target is not an existing absolute file.' }
        $actualFull=[IO.Path]::GetFullPath((Get-Item -LiteralPath $target).FullName)
        $expectedFull=[IO.Path]::GetFullPath((Get-Item -LiteralPath $appPath).FullName)
        if (-not [string]::Equals($actualFull,$expectedFull,[StringComparison]::OrdinalIgnoreCase)) {
            throw "Unexpected Start menu shortcut target. Actual: [$actualFull]; expected: [$expectedFull]"
        }
        if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -ne $ExeDigest.ToLowerInvariant()) { throw 'Shortcut points to unexpected executable bytes.' }
    } else { Write-Host 'COM returned no TargetPath; real shell-link launch is required below.' }
    # Test the actual user entry point even if WScript COM cannot resolve the shortcut.
    # Do not substitute a direct executable launch for this acceptance test.
    if (@(Get-Process -Name Diary -ErrorAction SilentlyContinue).Count -ne 0) { throw 'Diary was already running before shortcut test.' }
    Start-Process -FilePath $shortcut
    $expectedFull=[IO.Path]::GetFullPath((Get-Item -LiteralPath $appPath).FullName)
    Wait-For {
        @((Get-Process -Name Diary -ErrorAction SilentlyContinue) | Where-Object {
          $_.MainWindowHandle -ne 0 -and $_.Path -and [string]::Equals([IO.Path]::GetFullPath($_.Path), $expectedFull, [StringComparison]::OrdinalIgnoreCase)
        }).Count -eq 1
    } 60 'actual Start menu shortcut launches expected installed Diary'
    $launch=@((Get-Process -Name Diary -ErrorAction SilentlyContinue) | Where-Object {
      $_.MainWindowHandle -ne 0 -and $_.Path -and [string]::Equals([IO.Path]::GetFullPath($_.Path), $expectedFull, [StringComparison]::OrdinalIgnoreCase)
    })[0]
    if ($launch.MainWindowTitle -ne 'Дневник' -or (Get-FileHash -LiteralPath $launch.Path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $ExeDigest.ToLowerInvariant()) { throw 'Shortcut launched unexpected window or executable.' }
    if (-not $launch.CloseMainWindow() -or -not $launch.WaitForExit(30000)) { throw 'Shortcut-launched Diary did not close cleanly.' }
    Wait-For { @(Get-Process -Name Diary -ErrorAction SilentlyContinue).Count -eq 0 } 15 'all shortcut-launched Diary processes exited'
    Write-Host 'PASS actual Start menu shortcut opens the exact installed executable and window.'
    Write-Host 'PASS installed app, manifest assets, Start menu shortcut, uninstall registration.'
}
function Test-App([bool]$NewFeatures=$false,[bool]$RestoredMaximized=$false) {
    # Ensure the app cannot inherit the draft-download GitHub credential.
    Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue
    Remove-Item Env:GITHUB_TOKEN -ErrorAction SilentlyContinue
    # First launch exactly as the normal shortcut would, without special flags.
    $normal=Start-Process -FilePath $appPath -PassThru
    Wait-For { $normal.Refresh(); if ($normal.HasExited) { throw 'Normal app launch exited before window.' }; $normal.MainWindowHandle -ne 0 } 60 'normal native Electron window'
    if ($normal.MainWindowTitle -ne 'Дневник') { throw 'Unexpected normal native window title.' }
    if ($RestoredMaximized) {
      $restored=[System.Windows.Automation.AutomationElement]::FromHandle($normal.MainWindowHandle).GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
      Wait-For { $restored.Current.WindowVisualState -eq [System.Windows.Automation.WindowVisualState]::Maximized } 15 'maximized restored after process restart'
    }
    if (-not $normal.CloseMainWindow() -or -not $normal.WaitForExit(30000)) { throw 'Normal app did not close cleanly.' }
    Write-Host 'PASS normal native launch and exit, no command-line flags.'
    # Accessibility switch only enables the real renderer accessibility tree.
    $p=Start-Process -FilePath $appPath -ArgumentList '--force-renderer-accessibility' -PassThru
    $window=$null
    Wait-For { $p.Refresh(); if ($p.HasExited) { throw 'App exited before displaying its window.' }; $p.MainWindowHandle -ne 0 } 60 'Electron main window'
    $window=[System.Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
    if ($window.Current.Name -ne 'Дневник') { throw 'Unexpected native window title.' }
    if ($NewFeatures -or $RestoredMaximized) {
      # Prior beta.1 completed onboarding in this same persistent Chromium profile.
      # Do not silently skip onboarding again after install-over.
      Wait-For {
        @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition)|Where-Object{ -not $_.Current.IsOffscreen -and $_.Current.Name -eq 'Стена' }).Count -eq 1
      } 45 'onboarding remains completed after upgrade/restart'
    }
    Wait-For { (Invoke-KnownButton $window '^Пропустить настройку$') -or @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition)|Where-Object{ $_.Current.Name -match '^Стена$' }).Count -eq 1 } 45 'onboarding or main tabs'
    $headings = [ordered]@{'Стена'='Расписание уроков';'ДЗ'='Домашка';'Рейтинг'='Рейтинг';'Оценки'='Оценки';'Учебники'='Учебники и ГДЗ';'Агенты'='Агент-помощник'}
    foreach ($tab in $headings.Keys) {
        Wait-For { Invoke-KnownButton $window ('^'+[regex]::Escape($tab)+'$') } 15 "tab $tab"
        $heading = $headings[$tab]
        $nameCondition = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,$heading)
        Wait-For {
            @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$nameCondition) | Where-Object {
                -not $_.Current.IsOffscreen -and $_.Current.ControlType -notin @([System.Windows.Automation.ControlType]::Button,[System.Windows.Automation.ControlType]::TabItem,[System.Windows.Automation.ControlType]::Hyperlink)
            }).Count -gt 0
        } 15 "visible section $heading"
        $p.Refresh(); if ($p.HasExited) { throw "App crashed after $tab" }
    }
    if ($NewFeatures) {
        # Actual system keyboard events; no injected renderer script or debug port.
        # WScript COM previously returned an empty shortcut TargetPath and
        # Ctrl+1 timed out on both hosts. Check real foreground PID, and focus
        # a known navigation button rather than an input/editable field.
        [void][DiaryNativeKeys]::SetForegroundWindow($p.MainWindowHandle)
        $activeTab=@($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition) | Where-Object { $_.Current.Name -eq 'Агенты' -and -not $_.Current.IsOffscreen -and $_.Current.IsEnabled })
        if ($activeTab.Count -ne 1) {throw 'Cannot uniquely identify visible navigation tab for keyboard focus.'}
        $activeTab[0].SetFocus()
        # The ARM runner may deny SetForegroundWindow from a background process.
        # Click the already-identified tab only if the actual screen point is
        # owned by this Diary process. This is a genuine user-like foreground click.
        if ([DiaryNativeKeys]::ForegroundProcess() -ne $p.Id) {
            $point=$activeTab[0].GetClickablePoint()
            [DiaryNativeKeys]::ClickVerified([int]$point.X,[int]$point.Y,[uint32]$p.Id)
        }
        Wait-For { [DiaryNativeKeys]::ForegroundProcess() -eq $p.Id } 10 'native Diary foreground window'
        Wait-For { $activeTab[0].Current.HasKeyboardFocus } 10 'keyboard focus on non-editable navigation tab'
        Write-Host 'Native keyboard input: foreground app and focused non-editable navigation verified.'
        $n=0
        foreach ($heading in $headings.Values) {
            $n++
            Send-DiaryKeys $p.Id 0x11 (0x30+$n)
            $condition=[System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,$heading)
            Wait-For {
                @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$condition)|Where-Object { -not $_.Current.IsOffscreen -and $_.Current.ControlType -notin @([System.Windows.Automation.ControlType]::Button,[System.Windows.Automation.ControlType]::TabItem,[System.Windows.Automation.ControlType]::Hyperlink) }).Count -gt 0
            } 15 "shortcut Ctrl+$n opens $heading"
        }
        Send-DiaryKeys $p.Id 0x11 0x4b
        $search=[System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty,'Закрыть поиск')
        Wait-For { @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$search)|Where-Object{ -not $_.Current.IsOffscreen }).Count -eq 1 } 15 'native Ctrl+K'
        Send-DiaryKeys $p.Id 0x11 0x31
        Start-Sleep -Milliseconds 500
        if (@($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$search)|Where-Object{ -not $_.Current.IsOffscreen }).Count -ne 1) {throw 'Shortcut closed active search.'}
        Send-DiaryKeys $p.Id 0x12 0x25
        Wait-For { @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$search)|Where-Object{ -not $_.Current.IsOffscreen }).Count -eq 0 } 15 'native Alt+Left closes search'
        # Exact v5 settings hub: "Оформление" is a heading, not a button;
        # the MESH category button says "МЭШ Подключение и диагностика".
        # First require that focus has returned to the search trigger.
        Wait-For { @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition)|Where-Object{ -not $_.Current.IsOffscreen -and $_.Current.Name -eq 'Поиск по дневнику' -and $_.Current.HasKeyboardFocus }).Count -eq 1 } 8 'focus restored after search back'
        Send-DiaryKeys $p.Id 0x11 0xbc
        Wait-For {
          $buttons=@($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$buttonCondition)|Where-Object{ -not $_.Current.IsOffscreen })
          @($buttons|Where-Object{$_.Current.Name -match 'МЭШ.*Подключение и диагностика'}).Count -eq 1 -and
          @($buttons|Where-Object{$_.Current.Name -match 'ИИ-сервис' }).Count -eq 1 -and
          @($buttons|Where-Object{$_.Current.Name -match 'Профиль.*Имя и настройки входа'}).Count -eq 1
        } 15 'native Ctrl+, actual v5 settings hub categories'
        Write-Host 'PASS native Ctrl+1..6, Ctrl+K, protected search, Alt+Left, Ctrl+, settings hub.'
        Send-DiaryKeys $p.Id 0 0x1b
        Send-DiaryKeys $p.Id 0 0x70
        Wait-For { @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$textCondition)|Where-Object{ -not $_.Current.IsOffscreen -and $_.Current.Name -match 'Управление Дневником с клавиатуры' }).Count -gt 0 -or @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)|Where-Object{ $_.Current.Name -eq 'Горячие клавиши' }).Count -gt 0 } 15 'F1 native help'
        Send-DiaryKeys $p.Id 0 0x0d
        # A real WindowPattern maximize operation; persist, then confirm normal
        # and maximized state on restart through on-disk geometry and native UI.
        $wp=$window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern)
        $wp.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Normal)
        $tp=$window.GetCurrentPattern([System.Windows.Automation.TransformPattern]::Pattern)
        if (-not $tp.Current.CanResize) {throw 'Native window cannot resize.'}
        $tp.Resize(800,600)
        Start-Sleep -Milliseconds 800
        $stateFile=Join-Path $dataRoot 'window-state.json'
        $saved=Get-Content -Raw -LiteralPath $stateFile|ConvertFrom-Json
        if ($saved.version -ne 1 -or $saved.maximized -or $saved.bounds.width -lt 360 -or $saved.bounds.height -lt 420) {throw 'Normal geometry not persisted.'}
        $wp.SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Maximized)
        Start-Sleep -Milliseconds 800
        if (-not (Get-Content -Raw -LiteralPath $stateFile|ConvertFrom-Json).maximized) {throw 'Maximized state not persisted.'}
        Write-Host 'PASS native section shortcuts, protected search, back, settings, F1 and window geometry.'
    }
    if (-not $p.CloseMainWindow()) { throw 'Cannot close app normally.' }
    if (-not $p.WaitForExit(30000)) { throw 'App did not exit normally.' }
    Write-Host 'PASS real native Electron window, onboarding and six navigation controls.'
}
Invoke-Wizard $PreviousSetup 'install'
Check-Installed '0.1.0-beta.1' $PreviousExeSha256
Test-App
New-Item -ItemType Directory -Path $dataRoot -Force|Out-Null
$sentinel=Join-Path $dataRoot 'qa-do-not-delete.txt'
Set-Content -LiteralPath $sentinel -Value 'test fixture only' -Encoding UTF8
Invoke-Wizard $Setup 'upgrade'
Check-Installed '0.1.0-beta.2' $ExpectedExeSha256
if ((Get-Content -Raw -LiteralPath $sentinel).Trim() -ne 'test fixture only') { throw 'Upgrade removed or changed local data.' }
Test-App $true
Test-App $false $true
Invoke-Wizard $uninstallPath 'uninstall'
Wait-For { -not (Test-Path $uninstallPath) -and -not (Test-Path (Join-Path $installRoot 'app')) } 20 'uninstaller cleanup'
if ((Test-Path $appPath) -or (Test-Path $reg) -or (Get-Content -Raw -LiteralPath $sentinel).Trim() -ne 'test fixture only') { throw 'Uninstall did not preserve data or remove program registration.' }
Write-Host "PASS native $Architecture install, launch, update-over and uninstall with local data preserved."
