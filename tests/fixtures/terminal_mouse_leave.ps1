param([string]$Modes)

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class LeaveConsoleMode {
  [DllImport("kernel32.dll")]
  public static extern IntPtr GetStdHandle(int kind);
  [DllImport("kernel32.dll")]
  public static extern bool SetConsoleMode(IntPtr handle, uint mode);
}
'@

$escape = [char]27
$enable = -join ($Modes.Split('+') | ForEach-Object { "$escape[?${_}h" })
[Console]::Write("$escape[?1049h$enable$escape[2J$escape[H")
if (-not [LeaveConsoleMode]::SetConsoleMode([LeaveConsoleMode]::GetStdHandle(-10), 0x0208)) { exit 3 }
[Console]::Write('LEAVE_READY')
# Show each input sequence. Q ends the program's input.
$inputStream = [Console]::OpenStandardInput()
do {
  $byte = $inputStream.ReadByte()
  if ($byte -eq 27) { [Console]::Write("`r`n") }
  elseif ($byte -ge 32) { [Console]::Write([char]$byte) }
} until ($byte -eq 81 -or $byte -lt 0)
Start-Sleep -Seconds 5
