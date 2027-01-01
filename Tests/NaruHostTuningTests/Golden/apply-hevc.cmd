@echo off
rem Naru: registry changes you approved. Only reg.exe; exit codes go to apply.log.
set "S=\\tsclient\Naru-Setup"
>"%S%\apply.started" echo started
>"%S%\apply.log" echo naru-apply 1
reg add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v AllowReverseConnectGraphicsCaps /t REG_DWORD /d 1 /f >nul 2>&1
>>"%S%\apply.log" echo add %errorlevel% HKLM\System\CurrentControlSet\Control\Terminal Server\AllowReverseConnectGraphicsCaps
reg add "HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services" /v HEVCModePreferred /t REG_DWORD /d 1 /f >nul 2>&1
>>"%S%\apply.log" echo add %errorlevel% HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\HEVCModePreferred
>"%S%\apply.done" echo done
