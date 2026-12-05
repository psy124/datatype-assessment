$ErrorActionPreference = "Stop"

try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch {
}

$port = 8765
$openBrowser = $false
$showHelp = $false

function Write-UsageError {
    param([string]$Message)
    [Console]::Error.WriteLine($Message)
    exit 2
}

for ($i = 0; $i -lt $args.Count; $i++) {
    $arg = [string]$args[$i]
    switch -Regex ($arg) {
        '^(--help|-h|-Help)$' {
            $showHelp = $true
        }
        '^(--open|-Open)$' {
            $openBrowser = $true
        }
        '^(--port|-Port)$' {
            if ($i + 1 -ge $args.Count) {
                Write-UsageError "--port 옵션에 포트 번호를 입력해 주세요."
            }
            $i++
            $parsedPort = 0
            if (-not [int]::TryParse([string]$args[$i], [ref]$parsedPort)) {
                Write-UsageError "--port 값은 1부터 65535 사이로 입력해 주세요."
            }
            $port = $parsedPort
        }
        '^--port=(.+)$' {
            $parsedPort = 0
            if (-not [int]::TryParse($Matches[1], [ref]$parsedPort)) {
                Write-UsageError "--port 값은 1부터 65535 사이로 입력해 주세요."
            }
            $port = $parsedPort
        }
        default {
            Write-UsageError ("알 수 없는 옵션입니다: " + $arg)
        }
    }
}

if ($showHelp) {
    Write-Output "자료형 평가 응답 수신 서버 (Windows 내장 서버 모드)"
    Write-Output "사용법: powershell -NoProfile -ExecutionPolicy Bypass -File assessment_server.ps1 [--port PORT] [--open]"
    Write-Output "  --port PORT   서버 포트 번호 (기본값: 8765, 범위: 1~65535)"
    Write-Output "  --open        교사용 화면을 기본 브라우저에서 엽니다."
    exit 0
}

if ($port -lt 1 -or $port -gt 65535) {
    Write-UsageError "--port 값은 1부터 65535 사이로 입력해 주세요."
}

$rootDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$studentHtmlPath = Join-Path $rootDir "자료형평가_학생용.html"
$teacherHtmlPath = Join-Path $rootDir "자료형평가_교사용.html"
$storePath = Join-Path $rootDir "assessment_submissions.json"
$sqlitePath = Join-Path $rootDir "assessment_submissions.sqlite3"

$csharpSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace AssessmentFallback
{
    public sealed class JsonParseException : Exception
    {
        public JsonParseException(string message) : base(message) { }
    }

    public sealed class StrictJsonParser
    {
        private const int MaxDepth = 64;
        private readonly string _text;
        private int _pos;

        private StrictJsonParser(string text)
        {
            _text = text;
            _pos = 0;
        }

        public static object Parse(string text)
        {
            if (text == null)
            {
                throw new JsonParseException("Null input");
            }
            StrictJsonParser parser = new StrictJsonParser(text);
            parser.SkipWhitespace();
            object value = parser.ParseValue(0);
            parser.SkipWhitespace();
            if (parser._pos != parser._text.Length)
            {
                throw new JsonParseException("Trailing characters");
            }
            return value;
        }

        public static string EscapeString(string value)
        {
            if (value == null)
            {
                return "null";
            }
            StringBuilder sb = new StringBuilder(value.Length + 2);
            sb.Append('"');
            for (int i = 0; i < value.Length; i++)
            {
                char c = value[i];
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20)
                        {
                            sb.Append("\\u");
                            sb.Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
                        }
                        else
                        {
                            sb.Append(c);
                        }
                        break;
                }
            }
            sb.Append('"');
            return sb.ToString();
        }

        private void SkipWhitespace()
        {
            while (_pos < _text.Length)
            {
                char c = _text[_pos];
                if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
                {
                    _pos++;
                }
                else
                {
                    break;
                }
            }
        }

        private object ParseValue(int depth)
        {
            if (depth > MaxDepth)
            {
                throw new JsonParseException("Max nesting depth exceeded");
            }
            if (_pos >= _text.Length)
            {
                throw new JsonParseException("Unexpected end of input");
            }

            char c = _text[_pos];
            if (c == '{') return ParseObject(depth + 1);
            if (c == '[') return ParseArray(depth + 1);
            if (c == '"') return ParseString();
            if (c == 't') return ParseLiteral("true", true);
            if (c == 'f') return ParseLiteral("false", false);
            if (c == 'n') return ParseLiteral("null", null);
            if (c == '-' || (c >= '0' && c <= '9')) return ParseNumber();

            throw new JsonParseException("Unexpected token");
        }

        private Dictionary<string, object> ParseObject(int depth)
        {
            _pos++; // '{'
            SkipWhitespace();
            Dictionary<string, object> dict = new Dictionary<string, object>(StringComparer.Ordinal);
            if (_pos < _text.Length && _text[_pos] == '}')
            {
                _pos++;
                return dict;
            }

            while (true)
            {
                SkipWhitespace();
                if (_pos >= _text.Length || _text[_pos] != '"')
                {
                    throw new JsonParseException("Expected object key string");
                }
                string key = ParseString();
                SkipWhitespace();
                if (_pos >= _text.Length || _text[_pos] != ':')
                {
                    throw new JsonParseException("Expected ':' after object key");
                }
                _pos++;
                SkipWhitespace();
                object val = ParseValue(depth);
                dict[key] = val;
                SkipWhitespace();
                if (_pos >= _text.Length)
                {
                    throw new JsonParseException("Unterminated object");
                }
                char next = _text[_pos];
                if (next == '}')
                {
                    _pos++;
                    return dict;
                }
                if (next != ',')
                {
                    throw new JsonParseException("Expected ',' or '}' in object");
                }
                _pos++;
            }
        }

        private List<object> ParseArray(int depth)
        {
            _pos++; // '['
            SkipWhitespace();
            List<object> list = new List<object>();
            if (_pos < _text.Length && _text[_pos] == ']')
            {
                _pos++;
                return list;
            }

            while (true)
            {
                SkipWhitespace();
                list.Add(ParseValue(depth));
                SkipWhitespace();
                if (_pos >= _text.Length)
                {
                    throw new JsonParseException("Unterminated array");
                }
                char next = _text[_pos];
                if (next == ']')
                {
                    _pos++;
                    return list;
                }
                if (next != ',')
                {
                    throw new JsonParseException("Expected ',' or ']' in array");
                }
                _pos++;
            }
        }

        private string ParseString()
        {
            _pos++; // opening '"'
            StringBuilder sb = new StringBuilder();
            while (_pos < _text.Length)
            {
                char c = _text[_pos++];
                if (c == '"')
                {
                    return sb.ToString();
                }
                if (c < 0x20)
                {
                    throw new JsonParseException("Unescaped control character in string");
                }
                if (c == '\\')
                {
                    if (_pos >= _text.Length)
                    {
                        throw new JsonParseException("Unterminated escape sequence");
                    }
                    char esc = _text[_pos++];
                    switch (esc)
                    {
                        case '"': sb.Append('"'); break;
                        case '\\': sb.Append('\\'); break;
                        case '/': sb.Append('/'); break;
                        case 'b': sb.Append('\b'); break;
                        case 'f': sb.Append('\f'); break;
                        case 'n': sb.Append('\n'); break;
                        case 'r': sb.Append('\r'); break;
                        case 't': sb.Append('\t'); break;
                        case 'u':
                            if (_pos + 4 > _text.Length)
                            {
                                throw new JsonParseException("Incomplete unicode escape");
                            }
                            string hex = _text.Substring(_pos, 4);
                            int codePoint;
                            if (!int.TryParse(hex, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out codePoint))
                            {
                                throw new JsonParseException("Invalid unicode escape");
                            }
                            _pos += 4;
                            sb.Append((char)codePoint);
                            break;
                        default:
                            throw new JsonParseException("Invalid escape character");
                    }
                }
                else
                {
                    sb.Append(c);
                }
            }
            throw new JsonParseException("Unterminated string");
        }

        private object ParseLiteral(string literal, object value)
        {
            if (_pos + literal.Length > _text.Length)
            {
                throw new JsonParseException("Invalid literal");
            }
            for (int i = 0; i < literal.Length; i++)
            {
                if (_text[_pos + i] != literal[i])
                {
                    throw new JsonParseException("Invalid literal");
                }
            }
            _pos += literal.Length;
            return value;
        }

        private object ParseNumber()
        {
            int start = _pos;
            if (_text[_pos] == '-')
            {
                _pos++;
                if (_pos >= _text.Length)
                {
                    throw new JsonParseException("Invalid number");
                }
            }

            if (_text[_pos] == '0')
            {
                _pos++;
            }
            else if (_text[_pos] >= '1' && _text[_pos] <= '9')
            {
                while (_pos < _text.Length && _text[_pos] >= '0' && _text[_pos] <= '9')
                {
                    _pos++;
                }
            }
            else
            {
                throw new JsonParseException("Invalid number");
            }

            bool isFloat = false;
            if (_pos < _text.Length && _text[_pos] == '.')
            {
                isFloat = true;
                _pos++;
                if (_pos >= _text.Length || _text[_pos] < '0' || _text[_pos] > '9')
                {
                    throw new JsonParseException("Invalid fractional number");
                }
                while (_pos < _text.Length && _text[_pos] >= '0' && _text[_pos] <= '9')
                {
                    _pos++;
                }
            }

            if (_pos < _text.Length && (_text[_pos] == 'e' || _text[_pos] == 'E'))
            {
                isFloat = true;
                _pos++;
                if (_pos < _text.Length && (_text[_pos] == '+' || _text[_pos] == '-'))
                {
                    _pos++;
                }
                if (_pos >= _text.Length || _text[_pos] < '0' || _text[_pos] > '9')
                {
                    throw new JsonParseException("Invalid exponent");
                }
                while (_pos < _text.Length && _text[_pos] >= '0' && _text[_pos] <= '9')
                {
                    _pos++;
                }
            }

            string raw = _text.Substring(start, _pos - start);
            if (!isFloat)
            {
                long longVal;
                if (long.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out longVal))
                {
                    return longVal;
                }
            }

            double doubleVal;
            if (!double.TryParse(raw, NumberStyles.Float, CultureInfo.InvariantCulture, out doubleVal) || double.IsNaN(doubleVal) || double.IsInfinity(doubleVal))
            {
                throw new JsonParseException("Number out of range");
            }
            return doubleVal;
        }
    }

    public static class PayloadValidator
    {
        private static readonly string[] StudentFields = new string[] { "studentId", "studentName" };
        private static readonly string[] ResponseFields = new string[]
        {
            "q1", "q1Label", "q2", "q2Label", "q3_1", "q3_2", "q4_1", "q4_2"
        };

        public static bool IsValid(object parsed)
        {
            Dictionary<string, object> root = parsed as Dictionary<string, object>;
            if (root == null) return false;

            object schemaObj;
            if (!root.TryGetValue("schemaVersion", out schemaObj) || !string.Equals(schemaObj as string, "1.0", StringComparison.Ordinal))
            {
                return false;
            }

            object submittedAtObj;
            if (!root.TryGetValue("submittedAt", out submittedAtObj) || !(submittedAtObj is string))
            {
                return false;
            }

            if (!HasStringFields(root, "student", StudentFields)) return false;
            if (!HasStringFields(root, "responses", ResponseFields)) return false;
            return true;
        }

        private static bool HasStringFields(Dictionary<string, object> root, string groupName, string[] fields)
        {
            object groupObj;
            if (!root.TryGetValue(groupName, out groupObj)) return false;
            Dictionary<string, object> group = groupObj as Dictionary<string, object>;
            if (group == null) return false;

            for (int i = 0; i < fields.Length; i++)
            {
                object val;
                if (!group.TryGetValue(fields[i], out val) || !(val is string))
                {
                    return false;
                }
            }
            return true;
        }
    }

    public sealed class SubmissionRecord
    {
        public long Number;
        public string RequestId;
        public string ReceivedAt;
        public string Payload;
    }

    public enum InsertStatus
    {
        Ok = 200,
        Conflict = 409,
        Deleted = 410
    }

    public sealed class SubmissionStore
    {
        private static readonly UTF8Encoding StrictUtf8NoBom = new UTF8Encoding(false, true);
        private readonly string _filePath;
        private readonly object _sync = new object();
        private readonly List<SubmissionRecord> _records = new List<SubmissionRecord>();
        private readonly Dictionary<long, SubmissionRecord> _byNumber = new Dictionary<long, SubmissionRecord>();
        private readonly Dictionary<string, SubmissionRecord> _byRequestId = new Dictionary<string, SubmissionRecord>(StringComparer.Ordinal);
        private long _nextNumber = 1;

        public SubmissionStore(string filePath)
        {
            _filePath = filePath;
        }

        public void Initialize()
        {
            lock (_sync)
            {
                if (!File.Exists(_filePath))
                {
                    SaveLocked();
                    return;
                }

                string raw = File.ReadAllText(_filePath, StrictUtf8NoBom);
                if (string.IsNullOrWhiteSpace(raw))
                {
                    SaveLocked();
                    return;
                }

                Dictionary<string, object> root = StrictJsonParser.Parse(raw) as Dictionary<string, object>;
                if (root == null)
                {
                    throw new InvalidDataException("저장 파일 형식이 올바르지 않습니다: " + _filePath);
                }

                long maxNumber = 0;
                object itemsObj;
                if (root.TryGetValue("submissions", out itemsObj))
                {
                    List<object> items = itemsObj as List<object>;
                    if (items == null)
                    {
                        throw new InvalidDataException("저장 파일의 submissions 형식이 올바르지 않습니다.");
                    }

                    for (int i = 0; i < items.Count; i++)
                    {
                        Dictionary<string, object> item = items[i] as Dictionary<string, object>;
                        if (item == null)
                        {
                            throw new InvalidDataException("저장 파일의 제출 항목 형식이 올바르지 않습니다.");
                        }

                        long number = ReadLong(item, "number");
                        string requestId = ReadString(item, "requestId");
                        string receivedAt = ReadString(item, "receivedAt");
                        string payload = ReadString(item, "payload");
                        if (number < 1 || string.IsNullOrEmpty(requestId))
                        {
                            throw new InvalidDataException("저장 파일에 유효하지 않은 제출 항목이 있습니다.");
                        }

                        SubmissionRecord rec = new SubmissionRecord
                        {
                            Number = number,
                            RequestId = requestId,
                            ReceivedAt = receivedAt,
                            Payload = payload
                        };
                        _records.Add(rec);
                        _byNumber[number] = rec;
                        _byRequestId[requestId] = rec;
                        if (number > maxNumber)
                        {
                            maxNumber = number;
                        }
                    }
                }

                _records.Sort(delegate(SubmissionRecord a, SubmissionRecord b)
                {
                    return a.Number.CompareTo(b.Number);
                });

                long storedNext = 1;
                object nextObj;
                if (root.TryGetValue("nextNumber", out nextObj))
                {
                    if (nextObj is long)
                    {
                        storedNext = (long)nextObj;
                    }
                    else if (nextObj is double)
                    {
                        storedNext = (long)(double)nextObj;
                    }
                }

                _nextNumber = Math.Max(1L, Math.Max(storedNext, maxNumber + 1));
            }
        }

        public InsertStatus InsertOrGet(string requestId, string receivedAt, string bodyText, out long number)
        {
            lock (_sync)
            {
                SubmissionRecord existing;
                if (_byRequestId.TryGetValue(requestId, out existing))
                {
                    number = existing.Number;
                    if (string.IsNullOrEmpty(existing.Payload))
                    {
                        return InsertStatus.Deleted;
                    }
                    if (!string.Equals(existing.Payload, bodyText, StringComparison.Ordinal))
                    {
                        return InsertStatus.Conflict;
                    }
                    return InsertStatus.Ok;
                }

                long assigned = _nextNumber;
                SubmissionRecord created = new SubmissionRecord
                {
                    Number = assigned,
                    RequestId = requestId,
                    ReceivedAt = receivedAt,
                    Payload = bodyText
                };

                _nextNumber = assigned + 1;
                _records.Add(created);
                _byNumber[assigned] = created;
                _byRequestId[requestId] = created;

                try
                {
                    SaveLocked();
                }
                catch
                {
                    _nextNumber = assigned;
                    _records.RemoveAt(_records.Count - 1);
                    _byNumber.Remove(assigned);
                    _byRequestId.Remove(requestId);
                    throw;
                }

                number = assigned;
                return InsertStatus.Ok;
            }
        }

        public void Query(long afterCursor, bool includeDeleted, out List<SubmissionRecord> batch, out List<long> deleted)
        {
            lock (_sync)
            {
                batch = new List<SubmissionRecord>();
                deleted = includeDeleted ? new List<long>() : null;

                for (int i = 0; i < _records.Count; i++)
                {
                    SubmissionRecord rec = _records[i];
                    if (rec.Number > afterCursor && !string.IsNullOrEmpty(rec.Payload))
                    {
                        if (batch.Count < 50)
                        {
                            batch.Add(new SubmissionRecord
                            {
                                Number = rec.Number,
                                RequestId = rec.RequestId,
                                ReceivedAt = rec.ReceivedAt,
                                Payload = rec.Payload
                            });
                        }
                    }
                    else if (includeDeleted && rec.Number <= afterCursor && string.IsNullOrEmpty(rec.Payload))
                    {
                        deleted.Add(rec.Number);
                    }
                }
            }
        }

        public void Delete(long number)
        {
            lock (_sync)
            {
                SubmissionRecord rec;
                if (!_byNumber.TryGetValue(number, out rec) || string.IsNullOrEmpty(rec.Payload))
                {
                    return;
                }

                string oldPayload = rec.Payload;
                string oldReceivedAt = rec.ReceivedAt;
                rec.Payload = "";
                rec.ReceivedAt = "";

                try
                {
                    SaveLocked();
                }
                catch
                {
                    rec.Payload = oldPayload;
                    rec.ReceivedAt = oldReceivedAt;
                    throw;
                }
            }
        }

        private void SaveLocked()
        {
            StringBuilder sb = new StringBuilder(1024);
            sb.Append("{\"version\":1,\"nextNumber\":");
            sb.Append(_nextNumber.ToString(CultureInfo.InvariantCulture));
            sb.Append(",\"submissions\":[");
            for (int i = 0; i < _records.Count; i++)
            {
                if (i > 0) sb.Append(',');
                SubmissionRecord rec = _records[i];
                sb.Append("{\"number\":");
                sb.Append(rec.Number.ToString(CultureInfo.InvariantCulture));
                sb.Append(",\"requestId\":");
                sb.Append(StrictJsonParser.EscapeString(rec.RequestId));
                sb.Append(",\"receivedAt\":");
                sb.Append(StrictJsonParser.EscapeString(rec.ReceivedAt));
                sb.Append(",\"payload\":");
                sb.Append(StrictJsonParser.EscapeString(rec.Payload));
                sb.Append('}');
            }
            sb.Append("]}");

            byte[] bytes = StrictUtf8NoBom.GetBytes(sb.ToString());
            string dir = Path.GetDirectoryName(_filePath);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string tmpPath = _filePath + ".tmp";
            using (FileStream fs = new FileStream(tmpPath, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(bytes, 0, bytes.Length);
                fs.Flush(true);
            }

            Exception lastError = null;
            for (int attempt = 0; attempt < 5; attempt++)
            {
                try
                {
                    if (File.Exists(_filePath))
                    {
                        File.Replace(tmpPath, _filePath, null, true);
                    }
                    else
                    {
                        File.Move(tmpPath, _filePath);
                    }
                    return;
                }
                catch (IOException ex)
                {
                    lastError = ex;
                    Thread.Sleep(25 * (attempt + 1));
                }
                catch (UnauthorizedAccessException ex)
                {
                    lastError = ex;
                    Thread.Sleep(25 * (attempt + 1));
                }
            }

            try
            {
                File.Copy(tmpPath, _filePath, true);
                File.Delete(tmpPath);
            }
            catch
            {
                if (lastError != null) throw lastError;
                throw;
            }
        }

        private static long ReadLong(Dictionary<string, object> dict, string key)
        {
            object val;
            if (!dict.TryGetValue(key, out val)) return 0;
            if (val is long) return (long)val;
            if (val is double) return (long)(double)val;
            return 0;
        }

        private static string ReadString(Dictionary<string, object> dict, string key)
        {
            object val;
            if (!dict.TryGetValue(key, out val)) return "";
            string str = val as string;
            return str ?? "";
        }
    }

    public sealed class HttpEndpointServer
    {
        private const int MaxHeaderBytes = 65536;
        private const int MaxHeaderLines = 100;
        private const int MaxBodyBytes = 256 * 1024;
        private const int SocketTimeoutMs = 10000;

        private static readonly UTF8Encoding StrictUtf8NoBom = new UTF8Encoding(false, true);
        private static readonly Regex AfterQueryRegex = new Regex("^after=([0-9]{1,16})$", RegexOptions.Compiled);
        private static readonly Regex DeletePathRegex = new Regex("^/api/submissions/([1-9][0-9]{0,15})$", RegexOptions.Compiled);
        private static readonly Regex ContentLengthRegex = new Regex("^[0-9]{1,9}$", RegexOptions.Compiled);
        private static readonly Regex SubmissionIdRegex = new Regex("^[0-9a-f]{32}$", RegexOptions.Compiled);

        private readonly TcpListener _listener;
        private readonly SubmissionStore _store;
        private readonly string _studentHtmlPath;
        private readonly string _teacherHtmlPath;
        private readonly bool _teacherAccess;
        private readonly HashSet<string> _allowedHosts;
        private readonly string _url;
        private volatile bool _stopped;
        private Thread _acceptThread;

        public HttpEndpointServer(
            string address,
            int port,
            SubmissionStore store,
            string studentHtmlPath,
            string teacherHtmlPath,
            bool teacherAccess)
        {
            _store = store;
            _studentHtmlPath = studentHtmlPath;
            _teacherHtmlPath = teacherHtmlPath;
            _teacherAccess = teacherAccess;

            IPAddress ip = IPAddress.Parse(address);
            _listener = new TcpListener(ip, port);
            _listener.Start();

            int boundPort = ((IPEndPoint)_listener.LocalEndpoint).Port;
            _allowedHosts = new HashSet<string>(StringComparer.Ordinal);
            AddAllowedHost(address, boundPort);
            if (teacherAccess)
            {
                AddAllowedHost("localhost", boundPort);
            }
            _url = "http://" + address + ":" + boundPort.ToString(CultureInfo.InvariantCulture);
        }

        public string Url
        {
            get { return _url; }
        }

        public void Start()
        {
            _acceptThread = new Thread(AcceptLoop);
            _acceptThread.IsBackground = true;
            _acceptThread.Start();
        }

        public void Stop()
        {
            _stopped = true;
            try
            {
                _listener.Stop();
            }
            catch
            {
            }
        }

        private void AddAllowedHost(string host, int port)
        {
            if (port == 80)
            {
                _allowedHosts.Add(host);
            }
            else
            {
                _allowedHosts.Add(host + ":" + port.ToString(CultureInfo.InvariantCulture));
            }
        }

        private void AcceptLoop()
        {
            while (!_stopped)
            {
                TcpClient client = null;
                try
                {
                    client = _listener.AcceptTcpClient();
                }
                catch (SocketException)
                {
                    if (_stopped) break;
                    continue;
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch
                {
                    if (_stopped) break;
                    continue;
                }

                if (client != null)
                {
                    ThreadPool.QueueUserWorkItem(HandleClientCallback, client);
                }
            }
        }

        private void HandleClientCallback(object state)
        {
            TcpClient client = (TcpClient)state;
            using (client)
            {
                try
                {
                    client.ReceiveTimeout = SocketTimeoutMs;
                    client.SendTimeout = SocketTimeoutMs;
                    using (NetworkStream stream = client.GetStream())
                    {
                        HandleRequest(stream);
                    }
                }
                catch
                {
                }
            }
        }

        private void HandleRequest(NetworkStream stream)
        {
            byte[] headerBuf = new byte[MaxHeaderBytes];
            int totalRead = 0;
            int headerEnd = -1;

            while (headerEnd < 0)
            {
                if (totalRead >= MaxHeaderBytes)
                {
                    SendError(stream, 431, "Request Header Fields Too Large");
                    return;
                }
                int n = stream.Read(headerBuf, totalRead, MaxHeaderBytes - totalRead);
                if (n <= 0)
                {
                    return;
                }
                int searchFrom = Math.Max(0, totalRead - 3);
                totalRead += n;
                headerEnd = FindHeaderEnd(headerBuf, searchFrom, totalRead);
            }

            string headerText = Encoding.ASCII.GetString(headerBuf, 0, headerEnd);
            string[] lines = headerText.Split(new string[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0 || string.IsNullOrEmpty(lines[0]))
            {
                SendError(stream, 400, "Bad Request");
                return;
            }
            if (lines.Length - 1 > MaxHeaderLines)
            {
                SendError(stream, 431, "Request Header Fields Too Large");
                return;
            }

            string[] reqParts = lines[0].Split(' ');
            if (reqParts.Length != 3 || !reqParts[2].StartsWith("HTTP/1.", StringComparison.Ordinal))
            {
                SendError(stream, 400, "Bad Request");
                return;
            }

            string method = reqParts[0];
            string rawTarget = reqParts[1];

            Dictionary<string, string> headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 1; i < lines.Length; i++)
            {
                string line = lines[i];
                int colon = line.IndexOf(':');
                if (colon <= 0)
                {
                    SendError(stream, 400, "Bad Request");
                    return;
                }
                string name = line.Substring(0, colon).Trim();
                string val = line.Substring(colon + 1).Trim();
                if (string.IsNullOrEmpty(name))
                {
                    SendError(stream, 400, "Bad Request");
                    return;
                }

                if (headers.ContainsKey(name))
                {
                    if (name.Equals("Host", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("Content-Length", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("Origin", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("Content-Type", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("X-Submission-Id", StringComparison.OrdinalIgnoreCase))
                    {
                        SendError(stream, 400, "Bad Request");
                        return;
                    }
                    headers[name] = headers[name] + ", " + val;
                }
                else
                {
                    headers[name] = val;
                }
            }

            if (!CheckHost(headers))
            {
                SendError(stream, 403, "Forbidden");
                return;
            }

            int bodyOffset = headerEnd + 4;
            int bufferedBodyLength = totalRead - bodyOffset;

            if (method == "GET")
            {
                HandleGet(stream, rawTarget, headers);
            }
            else if (method == "POST")
            {
                HandlePost(stream, rawTarget, headers, headerBuf, bodyOffset, bufferedBodyLength);
            }
            else if (method == "DELETE")
            {
                HandleDelete(stream, rawTarget, headers);
            }
            else
            {
                SendError(stream, 501, "Not Implemented");
            }
        }

        private bool CheckHost(Dictionary<string, string> headers)
        {
            string host;
            if (!headers.TryGetValue("Host", out host))
            {
                return false;
            }
            return _allowedHosts.Contains(host);
        }

        private static bool CheckOrigin(Dictionary<string, string> headers)
        {
            string origin;
            if (!headers.TryGetValue("Origin", out origin) || string.IsNullOrEmpty(origin))
            {
                return true;
            }
            string host;
            if (!headers.TryGetValue("Host", out host))
            {
                return false;
            }
            return string.Equals(origin, "http://" + host, StringComparison.Ordinal);
        }

        private void HandleGet(NetworkStream stream, string rawTarget, Dictionary<string, string> headers)
        {
            string path;
            string query;
            int qIndex = rawTarget.IndexOf('?');
            if (qIndex >= 0)
            {
                path = rawTarget.Substring(0, qIndex);
                query = rawTarget.Substring(qIndex + 1);
            }
            else
            {
                path = rawTarget;
                query = "";
            }

            if (path == "/")
            {
                path = _teacherAccess ? "/teacher" : "/student";
            }

            if (path == "/student")
            {
                SendFile(stream, _studentHtmlPath, "text/html; charset=utf-8");
                return;
            }

            if (path == "/teacher" && _teacherAccess)
            {
                SendFile(stream, _teacherHtmlPath, "text/html; charset=utf-8");
                return;
            }

            if (path == "/api/submissions" && _teacherAccess)
            {
                Match match = AfterQueryRegex.Match(query);
                if (!match.Success)
                {
                    SendError(stream, 400, "Bad Request");
                    return;
                }

                long cursor = long.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture);
                string incDelHeader;
                bool includeDeleted = headers.TryGetValue("X-Inbox-Include-Deleted", out incDelHeader) && incDelHeader == "1";

                List<SubmissionRecord> batch;
                List<long> deleted;
                try
                {
                    _store.Query(cursor, includeDeleted, out batch, out deleted);
                }
                catch
                {
                    SendError(stream, 503, "Service Unavailable");
                    return;
                }

                StringBuilder sb = new StringBuilder(512);
                if (includeDeleted)
                {
                    sb.Append("{\"submissions\":");
                }
                sb.Append('[');
                for (int i = 0; i < batch.Count; i++)
                {
                    if (i > 0) sb.Append(',');
                    SubmissionRecord rec = batch[i];
                    sb.Append("{\"number\":");
                    sb.Append(rec.Number.ToString(CultureInfo.InvariantCulture));
                    sb.Append(",\"receivedAt\":");
                    sb.Append(StrictJsonParser.EscapeString(rec.ReceivedAt));
                    sb.Append(",\"payload\":");
                    sb.Append(rec.Payload);
                    sb.Append('}');
                }
                sb.Append(']');
                if (includeDeleted)
                {
                    sb.Append(",\"deleted\":[");
                    for (int i = 0; i < deleted.Count; i++)
                    {
                        if (i > 0) sb.Append(',');
                        sb.Append(deleted[i].ToString(CultureInfo.InvariantCulture));
                    }
                    sb.Append("]}");
                }

                SendJson(stream, 200, "OK", sb.ToString());
                return;
            }

            SendError(stream, 404, "Not Found");
        }

        private void HandleDelete(NetworkStream stream, string rawTarget, Dictionary<string, string> headers)
        {
            Match match = DeletePathRegex.Match(rawTarget);
            if (!_teacherAccess || !match.Success)
            {
                SendError(stream, 404, "Not Found");
                return;
            }
            if (!CheckOrigin(headers))
            {
                SendError(stream, 403, "Forbidden");
                return;
            }

            long number = long.Parse(match.Groups[1].Value, CultureInfo.InvariantCulture);
            try
            {
                _store.Delete(number);
            }
            catch
            {
                SendError(stream, 503, "Service Unavailable");
                return;
            }

            string response =
                "HTTP/1.1 204 No Content\r\n" +
                "Cache-Control: no-store\r\n" +
                "Connection: close\r\n\r\n";
            byte[] data = Encoding.ASCII.GetBytes(response);
            stream.Write(data, 0, data.Length);
        }

        private void HandlePost(
            NetworkStream stream,
            string rawTarget,
            Dictionary<string, string> headers,
            byte[] headerBuf,
            int bodyOffset,
            int bufferedBodyLength)
        {
            if (rawTarget != "/api/submissions")
            {
                SendError(stream, 404, "Not Found");
                return;
            }
            if (!CheckOrigin(headers))
            {
                SendError(stream, 403, "Forbidden");
                return;
            }

            string transferEncoding;
            if (headers.TryGetValue("Transfer-Encoding", out transferEncoding) && !string.IsNullOrEmpty(transferEncoding))
            {
                SendError(stream, 415, "Unsupported Media Type");
                return;
            }

            string contentType;
            if (!headers.TryGetValue("Content-Type", out contentType))
            {
                SendError(stream, 415, "Unsupported Media Type");
                return;
            }
            string mediaType = contentType;
            int semi = mediaType.IndexOf(';');
            if (semi >= 0)
            {
                mediaType = mediaType.Substring(0, semi);
            }
            if (!string.Equals(mediaType.Trim(), "application/json", StringComparison.OrdinalIgnoreCase))
            {
                SendError(stream, 415, "Unsupported Media Type");
                return;
            }

            string lengthHeader;
            if (!headers.TryGetValue("Content-Length", out lengthHeader) || !ContentLengthRegex.IsMatch(lengthHeader))
            {
                SendError(stream, 400, "Bad Request");
                return;
            }
            int contentLength = int.Parse(lengthHeader, CultureInfo.InvariantCulture);
            if (contentLength <= 0)
            {
                SendError(stream, 400, "Bad Request");
                return;
            }
            if (contentLength > MaxBodyBytes)
            {
                SendError(stream, 413, "Payload Too Large");
                return;
            }

            string requestId;
            if (!headers.TryGetValue("X-Submission-Id", out requestId) || !SubmissionIdRegex.IsMatch(requestId))
            {
                SendError(stream, 400, "Bad Request");
                return;
            }

            string expectHeader;
            if (headers.TryGetValue("Expect", out expectHeader) &&
                string.Equals(expectHeader.Trim(), "100-continue", StringComparison.OrdinalIgnoreCase) &&
                bufferedBodyLength == 0)
            {
                byte[] cont = Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n");
                stream.Write(cont, 0, cont.Length);
            }

            byte[] body = new byte[contentLength];
            int copied = Math.Min(bufferedBodyLength, contentLength);
            if (copied > 0)
            {
                Buffer.BlockCopy(headerBuf, bodyOffset, body, 0, copied);
            }
            int offset = copied;
            while (offset < contentLength)
            {
                int n = stream.Read(body, offset, contentLength - offset);
                if (n <= 0)
                {
                    SendError(stream, 400, "Bad Request");
                    return;
                }
                offset += n;
            }

            string bodyText;
            object parsed;
            try
            {
                bodyText = StrictUtf8NoBom.GetString(body);
                parsed = StrictJsonParser.Parse(bodyText);
            }
            catch
            {
                SendError(stream, 400, "Bad Request");
                return;
            }

            if (!PayloadValidator.IsValid(parsed))
            {
                SendError(stream, 400, "Bad Request");
                return;
            }

            string receivedAt = DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss+00:00", CultureInfo.InvariantCulture);
            long number;
            InsertStatus status;
            try
            {
                status = _store.InsertOrGet(requestId, receivedAt, bodyText, out number);
            }
            catch
            {
                SendError(stream, 503, "Service Unavailable");
                return;
            }

            if (status == InsertStatus.Deleted)
            {
                SendError(stream, 410, "Gone");
                return;
            }
            if (status == InsertStatus.Conflict)
            {
                SendError(stream, 409, "Conflict");
                return;
            }

            SendJson(stream, 200, "OK", "{\"number\":" + number.ToString(CultureInfo.InvariantCulture) + "}");
        }

        private void SendFile(NetworkStream stream, string path, string contentType)
        {
            if (!File.Exists(path))
            {
                SendError(stream, 404, "Not Found");
                return;
            }
            byte[] data = File.ReadAllBytes(path);
            SendReply(stream, 200, "OK", data, contentType);
        }

        private void SendJson(NetworkStream stream, int statusCode, string reason, string json)
        {
            byte[] data = StrictUtf8NoBom.GetBytes(json);
            SendReply(stream, statusCode, reason, data, "application/json; charset=utf-8");
        }

        private void SendError(NetworkStream stream, int statusCode, string reason)
        {
            byte[] data = StrictUtf8NoBom.GetBytes(statusCode.ToString(CultureInfo.InvariantCulture) + " " + reason);
            SendReply(stream, statusCode, reason, data, "text/plain; charset=utf-8");
        }

        private static void SendReply(NetworkStream stream, int statusCode, string reason, byte[] data, string contentType)
        {
            string head =
                "HTTP/1.1 " + statusCode.ToString(CultureInfo.InvariantCulture) + " " + reason + "\r\n" +
                "Content-Type: " + contentType + "\r\n" +
                "Content-Length: " + data.Length.ToString(CultureInfo.InvariantCulture) + "\r\n" +
                "Cache-Control: no-store\r\n" +
                "X-Content-Type-Options: nosniff\r\n" +
                "Content-Security-Policy: frame-ancestors 'none'\r\n" +
                "Connection: close\r\n\r\n";
            byte[] headBytes = Encoding.ASCII.GetBytes(head);
            stream.Write(headBytes, 0, headBytes.Length);
            if (data.Length > 0)
            {
                stream.Write(data, 0, data.Length);
            }
        }

        private static int FindHeaderEnd(byte[] buf, int start, int length)
        {
            for (int i = start; i <= length - 4; i++)
            {
                if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10)
                {
                    return i;
                }
            }
            return -1;
        }
    }

    public sealed class AssessmentRuntime
    {
        private readonly List<HttpEndpointServer> _servers = new List<HttpEndpointServer>();
        private volatile bool _running;

        public bool IsRunning
        {
            get { return _running; }
        }

        public static string[] GetPrivateAddresses()
        {
            IPAddress[] raw;
            try
            {
                raw = Dns.GetHostAddresses(Dns.GetHostName());
            }
            catch
            {
                return new string[0];
            }

            SortedDictionary<uint, string> found = new SortedDictionary<uint, string>();
            for (int i = 0; i < raw.Length; i++)
            {
                IPAddress ip = raw[i];
                if (ip.AddressFamily != AddressFamily.InterNetwork) continue;
                byte[] b = ip.GetAddressBytes();
                bool isPrivate =
                    b[0] == 10 ||
                    (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
                    (b[0] == 192 && b[1] == 168);
                if (!isPrivate) continue;

                uint key = ((uint)b[0] << 24) | ((uint)b[1] << 16) | ((uint)b[2] << 8) | (uint)b[3];
                if (!found.ContainsKey(key))
                {
                    found[key] = ip.ToString();
                }
            }

            string[] result = new string[found.Count];
            found.Values.CopyTo(result, 0);
            return result;
        }

        public void Start(int port, string studentHtmlPath, string teacherHtmlPath, string storePath, bool openBrowser)
        {
            SubmissionStore store = new SubmissionStore(storePath);
            HttpEndpointServer teacher = new HttpEndpointServer("127.0.0.1", port, store, studentHtmlPath, teacherHtmlPath, true);
            _servers.Add(teacher);

            try
            {
                store.Initialize();
            }
            catch
            {
                Stop();
                throw;
            }

            Console.WriteLine("교사용 주소: " + teacher.Url + "/teacher");
            Console.WriteLine("같은 PC의 학생용 테스트 주소: " + teacher.Url + "/student");

            string[] privateAddresses = GetPrivateAddresses();
            int studentCount = 0;
            for (int i = 0; i < privateAddresses.Length; i++)
            {
                string address = privateAddresses[i];
                try
                {
                    HttpEndpointServer studentServer = new HttpEndpointServer(address, port, store, studentHtmlPath, teacherHtmlPath, false);
                    _servers.Add(studentServer);
                    studentCount++;
                    Console.WriteLine("학생에게 공유할 주소: " + studentServer.Url + "/student");
                }
                catch (Exception err)
                {
                    Console.WriteLine("학생용 주소를 열 수 없습니다 (" + address + "): " + err.Message);
                }
            }

            if (studentCount == 0)
            {
                Console.WriteLine("학생 기기와 같은 사설 네트워크에 연결한 뒤 서버를 다시 시작하면 공유 주소가 표시됩니다.");
            }
            Console.WriteLine("수업 중에는 이 창을 열어 두세요. 종료하려면 Ctrl+C를 누르세요.");

            _running = true;
            for (int i = 0; i < _servers.Count; i++)
            {
                _servers[i].Start();
            }

            if (openBrowser)
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo(teacher.Url + "/teacher");
                    psi.UseShellExecute = true;
                    Process.Start(psi);
                }
                catch
                {
                }
            }
        }

        public void Stop()
        {
            _running = false;
            for (int i = 0; i < _servers.Count; i++)
            {
                _servers[i].Stop();
            }
            _servers.Clear();
        }
    }
}
'@

if (-not ("AssessmentFallback.AssessmentRuntime" -as [type])) {
    Add-Type -TypeDefinition $csharpSource -Language CSharp
}

Write-Output "Python 없이 Windows 내장 서버 모드로 실행합니다."
if ((Test-Path $sqlitePath) -and -not (Test-Path $storePath)) {
    Write-Output "안내: 기존 Python용 DB(assessment_submissions.sqlite3)와 별도로 Windows 내장 모드 응답은 assessment_submissions.json에 저장됩니다."
}

$runtime = New-Object AssessmentFallback.AssessmentRuntime
try {
    $runtime.Start($port, $studentHtmlPath, $teacherHtmlPath, $storePath, $openBrowser)
    while ($runtime.IsRunning) {
        Start-Sleep -Milliseconds 200
    }
} finally {
    $runtime.Stop()
}
