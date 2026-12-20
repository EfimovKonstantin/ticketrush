# Запуск из корня репозитория в PowerShell
# .\scripts\monitor-tunnel.ps1
# Нужен клиент OpenSSH и настроенный псевдоним hlsec в ~/.ssh/config.
# До первого запуска сверьте отпечаток ключа VPS через доверенную консоль
# провайдера и добавьте проверенный ключ хоста в ~/.ssh/known_hosts.
# Если ключ изменился, выясните причину и повторите проверку.

$sshArgs = @(
    '-N'
    '-T'
    '-o', 'StrictHostKeyChecking=yes'
    '-o', 'ExitOnForwardFailure=yes'
    '-L', '127.0.0.1:3000:127.0.0.1:3000'
    '-L', '127.0.0.1:9090:127.0.0.1:9090'
    '-L', '127.0.0.1:8000:127.0.0.1:8000'
    'hlsec'
)

Write-Host 'После подключения откройте нужный адрес в браузере.'
Write-Host 'Grafana     http://localhost:3000'
Write-Host 'Prometheus  http://localhost:9090'
Write-Host 'Splunk      http://localhost:8000'
Write-Host 'Оставьте окно открытым. Для остановки нажмите Ctrl+C.'

& ssh.exe @sshArgs
if ($LASTEXITCODE -ne 0) {
    Write-Error 'Соединение прервано. Проверьте сообщение SSH выше, настройки hlsec и доступность локальных портов.'
    exit 1
}
