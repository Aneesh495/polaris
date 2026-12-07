# Byte-level regression for HTTP response framing and UTF-8 Content-Length.
body <- enc2utf8("{\"name\":\"Montr\u00e9al\"}")
conn <- rawConnection(raw(0), open = "wb")
packet <- tryCatch({
  polaris_write_http_json(conn, "200 OK", body)
  rawToChar(rawConnectionValue(conn))
}, finally = close(conn))

headers <- paste0(
  "HTTP/1.1 200 OK\r\n",
  "Content-Type: application/json; charset=utf-8\r\n",
  "Access-Control-Allow-Origin: *\r\n",
  "Content-Length: ", length(charToRaw(body)), "\r\n",
  "Connection: close\r\n\r\n"
)
assert_true(identical(charToRaw(packet), charToRaw(paste0(headers, body))),
            "HTTP response must contain CRLF framing and the full UTF-8 body")
