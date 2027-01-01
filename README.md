# http-backend-fetch

[`http-protocol`](https://github.com/egao1980/http-protocol) for a Common Lisp image in a web worker: the browser makes the requests. `send` is a synchronous `XMLHttpRequest`, `send-async` is `fetch`, with streamed bodies and cancellation.

The backend depends on protocols only. It calls its JavaScript half, [`js/http-fetch.js`](js/http-fetch.js), over [`js-bridge-protocol`](https://github.com/egao1980/js-bridge-protocol), so it needs a bridge backend at run time: [`js-bridge-backend-miser`](https://github.com/egao1980/js-bridge-backend-miser) in a browser, the loopback bridge in tests. An application takes both from [`cl-stack-web-worker`](https://github.com/egao1980/cl-stack-web-worker). A page that uses it: [cl-stack-demos `harness/http-fetch/`](https://github.com/egao1980/cl-stack-demos/tree/main/harness/http-fetch).

## Use

```lisp
(setf http-protocol:*http-backend* (http-backend-fetch:make-fetch-backend))

(http-protocol:response-body (http:get "https://example.org/data.json" :timeout 5))   ; octets
```

A streamed response. `on-data` is called when a chunk has come, at the end and on a failure:

```lisp
(http-protocol:send-async
 http-protocol:*http-backend* (http-protocol:make-http-client http-protocol:*http-backend*)
 (http-protocol:make-http-request :method :get :url "/log" :want-stream t)
 :callback
 (lambda (response)
   (let ((body (http-protocol:response-body response))
         (buffer (make-array 4096 :element-type '(unsigned-byte 8))))
     (setf (http-protocol:body-pipe-on-data body)
           (lambda ()
             (loop while (listen body)
                   for end = (http-protocol:stream-read-available body buffer)  ; signals the failure
                   until (zerop end)                                            ; the end
                   do (use (subseq buffer 0 end)))))))
 :error-callback #'report)
```

In the worker's script, load the file after `js-bridge.js`: `importScripts('miser-worker.js', 'js-bridge.js', 'http-fetch.js')`, and give the VM to `jsBridge.attach` (see [Bodies](#bodies)). The system registers it as the JavaScript module `"http-fetch"`, so a build finds it with `(js-bridge-protocol:js-modules)`.

## One thread

- `send` stops the worker until the response is there: no timer, no message, no other request. Use it for short requests.
- `send-async` returns at once and answers in later messages. Nothing here uses fibers: Miser has them, but [`concurrency-protocol`](https://github.com/egao1980/concurrency-protocol/issues/20) has no scheduler on them yet that a read could wait in.
- A streamed body is `http-protocol`'s pipe. A read that would wait signals `unsupported-operation`, because the message it waits for could never arrive. Ask `listen` first.
- The browser reads ahead: a chunk you do not read stays in memory. There is no back pressure.
- `cancel-request`, a cancel token and `close` on the body abort the `fetch`, and the connection ends. After `cancel-request` no callback runs, and the reader of a body gets `http-canceled`. `send` looks at the token once, before it starts.

## Bodies

A body crosses the bridge as octets beside the JSON. Whole requests in headless Edge 159, from the page to the worker and back, with a server on the same machine (medians, `run.js SITE BROWSER --measure`):

| | 100 octets | 1 MiB | 8 MiB | 1 MiB with 0.1.0 |
|---|---|---|---|---|
| response, binary | 3.4 ms | 9.5 ms | 45.5 ms | 1187 ms |
| response, UTF-8 | 3.0 ms | 11.0 ms | 49.6 ms | 1041 ms |
| request | 2.6 ms | 12.9 ms | 47.2 ms | 1562 ms |
| streamed response, binary | | 7.8 ms | 37.6 ms | 1239 ms |

This needs a bridge that moves octets natively: with `js-bridge-backend-miser` 0.2.0 the worker's script calls `jsBridge.attach(miser)`. Without it bodies still arrive, as base64, at the old cost. A request body from a stream, a multipart or a content-coded one is read into memory first.

## What the browser decides

An option that the browser does not leave to a script is never dropped silently: it signals `http-protocol:unsupported-operation`, whose `unsupported-operation-operation` is the name below, before anything is sent. The restart `continue` sends the request without the option.

| Option | Refused | What happens instead |
|---|---|---|
| `:verify` | anything but `t` | the browser checks certificates |
| `:proxy` | any | the browser's own settings. The system's are not looked up |
| `:pool` | anything but `t` | the browser keeps connections |
| `:max-redirects` | anything but 20, also 0 | the browser follows up to 20 and shows the last response; `response-url` is its URL, `response-history` is empty |
| `:cookies` | any, and a client jar with cookies in it | the browser keeps and sends cookies; `Set-Cookie` is not shown |
| `:accept-encoding`, `:decompress nil`, `:max-content-codings` | any choice | the browser asks and decodes. `Content-Encoding` and that `Content-Length` are left out |
| `:max-interim-responses` | any | 1xx responses are not shown |
| `:headers` | the names it keeps: `Host`, `Cookie`, `Origin`, `Referer`, `Sec-*`, …; in Edge also `User-Agent` | the browser is asked which, at each request with headers |
| `:content` | with `GET` and `HEAD` | |
| `:connect-timeout` | `(:connect n)` | use `:total` |
| `:read-timeout` | `(:read n)` in `send` | honoured in `send-async`: the longest silence |
| `:want-stream` | in `send` | `continue`: a stream over the whole body |
| `:retry` | in `send-async` | one attempt |
| `:credentials` | `:omit` in `send` | see below |
| `:cache` | what is no cache mode; in `send` any but `:default` | see [below](#the-browsers-cache). `continue`: the backend's mode, in `send` `:default` |

There is no way to go on with the methods `CONNECT`, `TRACE` and `TRACK`, with an `http-body-pipe` as the request body, or with a forced `:http-version` (`http-version-not-available`).

`:extras '(:credentials :include)` sends cookies to another origin too; `:omit` sends none. The default is `:same-origin`.

## The browser's cache

By default the browser may answer a request from its HTTP cache. If the last answer came with `Cache-Control: max-age=600` (GitHub Pages sends that), a request within ten minutes gets it again, **also when the network is off: a 200 and no `http-connection-error`**. A request that has to reach the server needs another [cache mode](https://developer.mozilla.org/en-US/docs/Web/API/Request/cache), on the backend or on the request, which wins:

```lisp
(http-backend-fetch:make-fetch-backend :cache :no-store)          ; for all its requests

(http-protocol:make-http-request :method :get :url "/board.json"
                                 :extras '(:cache :no-cache))     ; for this one
```

| Mode | Asks the server | Keeps the answer |
|---|---|---|
| `:default` | when the kept answer is too old, or there is none | yes |
| `:no-cache` | always; the server may say that the kept answer is still good (`ETag`) | yes |
| `:reload` | always | yes |
| `:no-store` | always | no |
| `:force-cache` | only when nothing is kept, however old | yes |

- Offline, `:no-cache`, `:reload` and `:no-store` signal `http-connection-error`. A service worker that answers the request itself goes before all of this.
- Anything else (`:only-if-cached` too, which the browser does not allow here) signals `unsupported-operation`, in `make-fetch-backend` already. `continue` goes on with `:default` there.
- `send` has no cache mode, because `XMLHttpRequest` has none: with a mode other than `:default`, the backend's included, it signals `unsupported-operation`. `:extras '(:cache :default)` takes the backend's mode back for one request. In Chrome the header `cache-control: no-cache` has the effect of `:reload`; to another origin it needs the server's permission (CORS).

Checked in headless Chrome 160, not in Firefox or Safari.

## Failures

| Condition | When |
|---|---|
| `http-connection-error` | no response: no connection, a CORS refusal, too many redirects. The browser does not tell a script which, and the message says so |
| `http-timeout-error` | the total or the read timeout |
| `http-incomplete-response` | `send-async`: the connection broke within the body. `send` cannot tell it from the first row |
| `http-response-too-large` | `:max-response-body-octets` (not for a streamed body), `:max-response-header-octets` |
| `http-protocol-error` | the browser rejects the request itself, for example its URL |
| `js-bridge-protocol:js-function-missing` | `http-fetch.js` is not loaded |

## Tests

- `cl-repo test`: the Lisp half on any Lisp, over the loopback bridge.
- [`tests/browser/`](tests/browser/): both halves on Miser's VM for a web worker, against a server on 127.0.0.1: `http-parity`'s cases and what a browser does differently, in a headless browser, and those that need none under Node.js. `build.sh` needs a built Miser checkout and says how; `run.js` runs them. Not in CI.

`http-parity` cases that are not covered: digest authentication, the redirect history and limit, session cookies in Lisp, HTTP/2 by request, SOCKS, and download and upload of files. A browser hides or decides these, or the worker has no files.

License: MIT
