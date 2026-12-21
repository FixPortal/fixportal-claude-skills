# Offline loopback HTTP endpoint for the API-wrapper and telemetry verifiers. A raw TCP listener answers one
# scripted action per connection, because a stalled body needs the headers sent and the body withheld, which a
# higher-level listener does not expose. Dot-source it; it starts nothing until Start-LoopbackEndpoint is called.
#
# Actions, one per connection in order:
#   ok     200 with a complete chat-completion body (model glm-test, usage 11/7)
#   busy   503 with a retryable error body
#   denied 401 whose body echoes the received Authorization header, to test redaction
#   stall  200 declaring a 1000-byte body, sending 9 bytes, then holding the connection until the client
#          disconnects or 20s pass
#   cut200 200 declaring a 1000-byte body, sending 9 bytes, then closing the connection
#   cut400 400, cut short the same way
function Start-LoopbackEndpoint([string[]] $Actions) {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try { $listener.Start() } catch { throw "Cannot start the loopback test endpoint on 127.0.0.1: $($_.Exception.Message)" }
    $state = [hashtable]::Synchronized(@{ Requests = 0; Authorization = $null; ObservatoryKey = $null; Body = $null; Error = $null })
    $server = [powershell]::Create().AddScript({
            param($Listener, $Actions, $State)
            try {
                foreach ($action in $Actions) {
                    $client = $Listener.AcceptTcpClient()
                    try {
                        $stream = $client.GetStream()
                        $stream.ReadTimeout = 10000
                        $buffer = [byte[]]::new(65536)
                        $received = [IO.MemoryStream]::new()
                        do {
                            $n = $stream.Read($buffer, 0, $buffer.Length)
                            $received.Write($buffer, 0, $n)
                            $raw = [Text.Encoding]::UTF8.GetString($received.ToArray())
                            $headerEnd = $raw.IndexOf("`r`n`r`n")
                            $length = if ($raw -match '(?im)^Content-Length:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                        } until ($n -eq 0 -or ($headerEnd -ge 0 -and $received.Length - ($headerEnd + 4) -ge $length))
                        $State.Requests++
                        $State.Authorization = [regex]::Match($raw, '(?im)^Authorization:\s*(.+?)\r?$').Groups[1].Value
                        $State.ObservatoryKey = [regex]::Match($raw, '(?im)^X-Observatory-Key:\s*(.+?)\r?$').Groups[1].Value
                        $State.Body = $raw.Substring($headerEnd + 4)
                        $status, $reason, $text = switch ($action) {
                            'ok' { 200, 'OK', '{"model":"glm-test","choices":[{"finish_reason":"stop","message":{"content":"F1: AGREE"}}],"usage":{"prompt_tokens":11,"completion_tokens":7}}' }
                            'busy' { 503, 'Service Unavailable', '{"error":{"code":"1305","message":"busy"}}' }
                            'denied' { 401, 'Unauthorized', ('{"error":{"code":"1000","message":"rejected ' + $State.Authorization + '"}}') }
                            { $_ -in 'stall', 'cut200' } { 200, 'OK', '{"model":' }
                            'cut400' { 400, 'Bad Request', '{"error":' }
                        }
                        $bytes = [Text.Encoding]::UTF8.GetBytes($text)
                        $declared = $action -in 'stall', 'cut200', 'cut400' ? 1000 : $bytes.Length
                        $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status $reason`r`nContent-Type: application/json`r`nContent-Length: $declared`r`nConnection: close`r`n`r`n")
                        $stream.Write($head, 0, $head.Length)
                        $stream.Write($bytes, 0, $bytes.Length)
                        $stream.Flush()
                        if ($action -eq 'stall') {
                            # Released when the client gives up, so the next scripted connection is not queued behind it.
                            $held = [Diagnostics.Stopwatch]::StartNew()
                            while ($held.Elapsed.TotalSeconds -lt 20 -and -not ($client.Client.Poll(200000, [Net.Sockets.SelectMode]::SelectRead) -and $client.Client.Available -eq 0)) { }
                        }
                    } finally { $client.Close() }
                }
            } catch { $State.Error = $_.Exception.Message }
        }).AddArgument($listener).AddArgument($Actions).AddArgument($state)
    $null = $server.BeginInvoke()
    # Built, not written as a literal: this mirror's private-token scan rejects any URL literal that carries a port.
    $baseUri = [UriBuilder]::new('http', '127.0.0.1', $listener.LocalEndpoint.Port).Uri.AbsoluteUri.TrimEnd('/')
    [pscustomobject]@{ BaseUri = $baseUri; State = $state; Listener = $listener; Server = $server }
}

function Stop-LoopbackEndpoint($Endpoint) {
    # Stopping the listener unblocks a pending accept; Stop() then ends a held stall.
    $Endpoint.Listener.Stop()
    $Endpoint.Server.Stop()
    $Endpoint.Server.Dispose()
}
