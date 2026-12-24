" File: LLMAgent.vim
" Description: AI-powered code assistant with a chat sidebar and one-shot
" queries. Two command families:
"   LLMChat  - multi-turn chat in the sidebar with tool-use (read_file,
"              write_file, patch, ls, find, grep, list_buffers)
"   LLMAsk   - one-shot free-form question / request
"   LLMAskExplain - one-shot: explain the selected code / word under cursor
"   LLMAskTrace   - one-shot: trace the call path / functions / variables of
"                   the selected code / word under cursor
"
" NOTE: one-shot commands (LLMAsk / LLMAskExplain / LLMAskTrace) send only the
" selected snippet — they do NOT pass tools, so on the 'api' backend the model
" cannot read other files or follow cross-file call paths. They work best on
" the 'acp' backend, where the agent has its own built-in tools and can
" explore the codebase on its own.
"
" Backends (g:llm_agent_backend):
"   'api' (default) - OpenAI-compatible API with function-calling tools.
"                     Model set with g:llm_agent_model.
"   'acp'           - ACP (Agent Client Protocol) JSON-RPC over stdio.
"                     Compatible ACP tools:
"                       - Claude: npx -y @agentclientprotocol/claude-agent-acp
"                       - Claude: npx -y claude-code-acp (Pro/Max subscription)
"                       - Gemini: gemini --experimental-acp -p ""  (built-in)
"                       - Copilot: copilot --acp --stdio          (built-in)
"                       - OpenCode: opencode acp
"
" Control commands:
"   :LLMChatReset   - wipe in-memory conversation state (keep the buffer)
"   :LLMChatStop    - cancel an in-flight turn
"   :LLMChatClear   - clear the chat buffer display
"   :LLMChatDebug   - toggle/set the request/response debug log
"   :LLMChatToggle  - open/close the sidebar
"   :LLMAgentSet    - switch the agent persona (assistant|debugger|reviewer)
"
" Slash commands (type in the Message input, starting with '/'):
"   /agent [name]   - switch agent persona; no arg shows current
"   /clear          - clear the chat display
"   /reset          - reset conversation history
"   /stop           - cancel the in-flight turn
"   /debug [on|off] - toggle request/response debug logging
"   /help           - show this list
"
" Features:
"   - Both writes and patches are QUEUED and shown as a color-coded diff for
"     approval before anything touches disk.
"   - patch tolerates messy model output (headerless @@, CRLF, BOM, unicode,
"     prose noise) and defaults to patch for small edits, write_file for
"     large/structural changes.
"   - After an ACP turn the agent writes files directly, so open buffers are
"     automatically reloaded from disk.
"   - Both backends are ASYNC: requests run in a background job and the editor
"     stays responsive (no freeze) while the model thinks. For 'api' a curl
"     job; for 'acp' a streaming stdio job. Responses are delivered via
"     callbacks, so Vim/Neovim never blocks.
"
" Dependencies: curl (for API mode), Node.js (for claude-agent-acp)
" Supported: Vim 8+, Neovim

" This file uses backslash line continuations; make sure they parse
" regardless of the user's 'cpoptions' (standard plugin pattern: drop 'C'
" while sourcing, restore at the bottom of the file).
let s:save_cpo = &cpoptions
set cpoptions-=C

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Settings
""""""""""""""""""""""""""""""""""""""""""""""""""""""
augroup LLMAgentGroup
    autocmd!
    autocmd VimResized * call LLMAgent_OnResize()
    autocmd VimLeavePre * call LLMAgent_Stop() | call LLMAgent_StopACP()
augroup END

" Sidebar log prefix colors. The mapping in LLMAgent_PrefixHiGroup returns
" these custom group names; the colors below are set explicitly so the
" look is the same regardless of the user's :colorscheme.
"   You   -> green  (user input)
"   Agent -> purple (LLM output)
"   Error -> red    (tool/API failures)
"   Warning -> yellow (non-fatal issues)
"   other -> gray   (Tool, Result, System, anything else)
hi default LLMAgentHiYou     ctermfg=82  guifg=#a6e3a1
hi default LLMAgentHiAgent   ctermfg=141 guifg=#cba6f7
hi default LLMAgentHiError   ctermfg=203 guifg=#f38ba8
hi default LLMAgentHiWarning ctermfg=228 guifg=#f9e2af
hi default LLMAgentHiOther   ctermfg=246 guifg=#a6adc8
" Diff preview colors: green for added lines, red for removed lines, and a
" muted header for the @@ hunk markers and file header.
hi default LLMAgentHiDiffAdd    ctermfg=114 guifg=#a6e3a1
hi default LLMAgentHiDiffDel    ctermfg=203 guifg=#f38ba8
hi default LLMAgentHiDiffHunk   ctermfg=141 guifg=#cba6f7
hi default LLMAgentHiDiffFile   ctermfg=246 guifg=#a6adc8
" Sidebar title bar. Linked to the theme's StatusLine group so it follows the
" user's colorscheme instead of a hardcoded color. StatusLine is the natural
" fit for a bar that spans the window width.
hi default link LLMAgentHiTitle StatusLine

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Variables
""""""""""""""""""""""""""""""""""""""""""""""""""""""
let g:llm_agent_backend          = get(g:, 'llm_agent_backend', 'api')
let g:llm_agent_api_url          = get(g:, 'llm_agent_api_url', 'http://localhost:11434/v1')
let g:llm_agent_api_key          = get(g:, 'llm_agent_api_key', '')
let g:llm_agent_model            = get(g:, 'llm_agent_model', 'deepseek-v4-flash:cloud')
" let g:llm_agent_model            = get(g:, 'llm_agent_model', 'qwen3.8:latest')
" let g:llm_agent_model          = get(g:, 'llm_agent_model', 'gemma4:12b-it-qat')
let g:llm_agent_enable_keymaps   = get(g:, 'llm_agent_enable_keymaps', 1)
let g:llm_agent_system_prompt    = get(g:, 'llm_agent_system_prompt', '')
let g:llm_agent_timeout          = get(g:, 'llm_agent_timeout', 180)
let g:llm_agent_prompt_explain   = get(g:, 'llm_agent_prompt_explain', 'Explain the following code concisely:')
let g:llm_agent_prompt_trace     = get(g:, 'llm_agent_prompt_trace', 'Trace the following code: identify the call path, the functions/variables involved, and how data flows through them. Be precise and reference file:line where useful:')
let g:llm_agent_tool_max_rounds  = get(g:, 'llm_agent_tool_max_rounds', 30)
let g:llm_agent_tool_confirm     = get(g:, 'llm_agent_tool_confirm', 1)
let g:llm_agent_sidebar          = get(g:, 'llm_agent_sidebar', 'right')
let g:llm_agent_acp_cmd          = get(g:, 'llm_agent_acp_cmd', 'opencode acp')
" Example: use opencode as the ACP backend (comment out the default above and
" uncomment one of these):
"   let g:llm_agent_backend = 'acp'
"   let g:llm_agent_acp_cmd = 'opencode acp'
"   let g:llm_agent_acp_cmd = 'npx -y @agentclientprotocol/claude-agent-acp'
" Debug mode. When enabled, every API request and response is appended to
" g:llm_agent_debug_file as JSON, one event per line. You can then share
" the log to debug why the LLM is misbehaving. Default off (no log file).
let g:llm_agent_debug             = get(g:, 'llm_agent_debug', 0)
let g:llm_agent_debug_file        = get(g:, 'llm_agent_debug_file', '/tmp/LLMAgent_Debug.log')
" History compaction: tool results from rounds older than this many assistant
" tool rounds are replaced by a one-line stub before the next request, so a
" long session does not re-send every earlier read_file result on every round.
let g:llm_agent_history_keep_rounds = get(g:, 'llm_agent_history_keep_rounds', 4)

function! LLMAgent_GetSidebarWidth()
    return max([40, float2nr(&columns * 0.3)])
endfunction

function! LLMAgent_GetInputHeight()
    return max([5, min([10, float2nr(&lines * 0.15)])])
endfunction

""""    Editor-compat job helpers (vim 8 job API vs nvim job API)

" Start a background command. a:cmd is a shell command string; it is always
" run through `bash -c` as ONE argument (a List argv, so no tokenization):
"   - Vim's job_start(string) word-splits and execs directly — no shell —
"     so redirects like `2>` would be passed to the program as literal argv.
"   - Nvim's jobstart(string) runs via the shell, but the List form works
"     there too and keeps both editors identical.
" a:on_stdout is optional; when given, the job's stdout is streamed to it
" (needed for ACP's newline-delimited JSON protocol). Returns a job handle
" or v:null if the job could not be started.
function! LLMAgent_JobStart(cmd, on_exit, ...)
    let l:OnStdout = get(a:, 1, '')
    let l:argv = ['bash', '-c', a:cmd]
    if has('nvim')
        let l:opts = {'on_exit': a:on_exit}
        if !empty(l:OnStdout)
            let l:opts['on_stdout'] = l:OnStdout
        endif
        let l:job = jobstart(l:argv, l:opts)
        return (type(l:job) == v:t_number && l:job > 0) ? l:job : v:null
    endif
    let l:opts = {'exit_cb': a:on_exit, 'mode': 'nl'}
    if !empty(l:OnStdout)
        let l:opts['out_cb'] = l:OnStdout
    endif
    let l:job = job_start(l:argv, l:opts)
    return (job_status(l:job) ==# 'fail') ? v:null : l:job
endfunction

" True if the job handle is a running process. Nvim stores a channel id
" (number); Vim stores a Job object, so guard the type before calling
" job_status (a direct call on a number throws E121/E1176 under Vim).
function! LLMAgent_JobRunning(job)
    if a:job is v:null
        return 0
    endif
    if has('nvim')
        return type(a:job) == v:t_number && a:job > 0
    endif
    return type(a:job) == v:t_job && job_status(a:job) ==# 'run'
endfunction

" Stop a job. Safe to call on stale/-1/v:null handles; failures are
" swallowed (the process may have exited between the check and the stop).
function! LLMAgent_JobStop(job)
    if has('nvim')
        if type(a:job) == v:t_number && a:job > 0
            try | call jobstop(a:job) | catch | endtry
        endif
    else
        if type(a:job) == v:t_job
            try | call job_stop(a:job) | catch | endtry
        endif
    endif
endfunction

" Pump the event loop while a callback-driven job works. Nvim needs
" jobwait(); Vim dispatches job callbacks on timers/input, so sleep.
function! LLMAgent_JobWaitJob(job, ms)
    if has('nvim')
        call jobwait([a:job], a:ms)
    else
        execute 'sleep ' . a:ms . 'm'
    endif
endfunction

" Script-local state for multi-turn conversation
let s:llm_agent_messages = []
let s:llm_agent_write_list = []
let s:llm_agent_response_text = ''

" Agent roles: each is a distinct system-prompt persona. The active one is
" s:llm_agent_current (default 'assistant'); switch with :LLMAgentSet.
let s:llm_agent_roles = {
    \ 'assistant': 'You are a helpful coding assistant. Be concise and direct. When asked to generate or fix code, return only the code.',
    \ 'debugger': 'You are a senior debugging specialist. Reproduce the bug, trace the code path to its root cause, then apply a minimal fix and verify it. Be rigorous and precise.',
    \ 'reviewer': 'You are a code reviewer. Read for correctness, security, and style. Report issues with file:line references and concrete suggestions.',
    \ }
let s:llm_agent_current = 'assistant'
" Paths that the LLM has just tried (and failed) to patch in this
" conversation. Used to strongly nudge the next turn toward write_file.
let s:llm_agent_patch_fails = {}

" The diff text that last failed for each path. The retry-loop breaker
" only refuses an identical re-submission of a diff that failed several
" times — a fresh, different diff is always allowed through so a good
" attempt can clear the tracker instead of being locked out.
let s:llm_agent_patch_fail_diffs = {}

" Bump the patch-failure counter for a path and remember the diff that
" failed, so the retry-loop breaker at LLMAgent_ToolPatch can refuse only
" an identical re-submission.
function! LLMAgent_RecordPatchFail(path, diff)
    let s:llm_agent_patch_fails[a:path] = get(s:llm_agent_patch_fails, a:path, 0) + 1
    let s:llm_agent_patch_fail_diffs[a:path] = a:diff
endfunction

" Paths that the LLM has read in this conversation. patch and write_file
" check this to enforce "read before modify".
let s:llm_agent_read_files = {}

" Cap on the numbered text one read_file call returns, in characters.
let s:llm_agent_read_max_chars = 50000

" Only tool results longer than this are stubbed by LLMAgent_CompactHistory;
" short results are cheap and may still carry useful facts.
let s:llm_agent_compact_min_chars = 200

" ACP (Agent Client Protocol) state
" s:acp_job_id is a job handle: nvim channel id (number) or Vim Job object;
" v:null when idle. Never compare it with numbers — use LLMAgent_ACPOpen().
let s:acp_job_id = v:null
let s:acp_session_id = ''
let s:acp_pending_reqs = {}
let s:acp_prompt_resolved = 0
" Set to 1 once the ACP initialize/initialized handshake completes. The
" server refuses session/new until this is done.
let s:acp_initialized = 0
" Agent name reported by the ACP server in the initialize response
" (e.g. "OpenCode", "Claude Code"). Used in the status line.
let s:acp_agent_name = ''
let s:acp_write_list = []
let s:acp_response_text = ''
let s:acp_turn_error = ''
let s:acp_next_req_id = 1
let s:acp_terminal_output = ''
" Async ACP turn state machine. The ACP backend is callback-driven so Vim
" stays responsive while the agent thinks (jobwait would block the editor).
" s:acp_phase is the step we are waiting on: '' (idle), 'initialize',
" 'session_new', 'prompt', or 'oneshot'. s:acp_callback is the Funcref to
" invoke when that step's response arrives (via LLMAgent_HandleACPMessage).
let s:acp_phase = ''
let s:acp_callback = ''
" Stashed display params for the async one-shot (ask/explain/write) path.
let s:acp_oneshot_ctx = {}
" Prompt text for the in-flight turn, and whether it is a chat turn
" ('chat') or a one-shot query ('oneshot').
let s:acp_prompt_text = ''
let s:acp_mode = ''
" Callback for the async one-shot path (LLMAgent_ACPOneShot).
let s:acp_oneshot_cb = ''

" Async API (curl) job state for the 'api' backend. While a request is in
" flight s:llm_agent_api_job is a live job handle (nvim: channel id number,
" vim: Job object) and the entry points refuse to start a new turn (use
" :LLMStop to cancel). v:null means idle. The callback is a Funcref invoked
" with the parsed response dict (same shape LLMAgent_CallAPI returns).
" NOTE: never compare the job handle with `> 0` — under Vim it is a Job
" object and any arithmetic comparison throws E910.
let s:llm_agent_api_job = v:null
let s:llm_agent_api_cb = ''
let s:llm_agent_api_outfile = ''
let s:llm_agent_api_errfile = ''
let s:llm_agent_api_bodyfile = ''
" Agent tool-loop state (was implicit in the old synchronous for-loop).
let s:llm_agent_turn = 0
let s:llm_agent_tools = []
" Consecutive empty/unproductive turns in the tool loop. Used to nudge the
" model to recover instead of silently ending the turn, capped so it can't
" loop forever. Reset on any productive turn (tool calls or non-empty text).
let s:llm_agent_empty_count = 0
" Stashed display params for the single-shot (ask/explain/write) path, used by
" LLMAgent_OnSingleResponse after the async response arrives.
let s:llm_agent_single_ctx = {}

" Animated "thinking" spinner. While an async turn is in flight a timer spins
" an ASCII/braille frame over the current "thinking..." line in the chat so the
" user sees the agent is busy. When the turn resolves we stop the timer and
" freeze the line as a plain (non-animated) note, exactly like the static
" "thinking..." the old synchronous path left behind.
" Frames are a 3-dot arc rotating CLOCKWISE. Out of the 8 braille dots only 3
" are lit, so the empty portion is ~5/8 — a little more than half — which reads
" as a calm, clearly-busy spinner rather than a near-full ring.
let s:llm_spinner_frames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏']
let s:llm_spinner_active = 0
let s:llm_spinner_timer = 0
let s:llm_spinner_frame = 0
let s:llm_spinner_buf = -1
let s:llm_spinner_ln = 0
let s:llm_spinner_msg = ''

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Tool Definitions (OpenAI function-calling format)
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_GetToolDefinitions()
    let l:read_params = {'type': 'object', 'properties': {'path': {'type': 'string', 'description': 'Path to the file. Absolute, ~/-relative, git-root-relative (e.g. scripts/module/LLMAgent.vim), or a bare name next to the working buffer.'}, 'start_line': {'type': 'integer', 'description': 'Optional: 1-based start line.'}, 'end_line': {'type': 'integer', 'description': 'Optional: 1-based inclusive end line. Omit for the whole file.'}}, 'required': ['path']}
    let l:read = {'type': 'function', 'function': {'name': 'read_file', 'description': 'Read file contents with every line numbered (e.g. "  42| code"). Pass start_line and end_line to read only the lines you need; a full read of a large file is truncated past 50K characters. Returns any pending queued changes for the file, not just what is on disk.', 'parameters': l:read_params}}

    let l:write_params = {'type': 'object', 'properties': {'path': {'type': 'string', 'description': 'Path to the file. Same rules as read_file.'}, 'content': {'type': 'string', 'description': 'The COMPLETE new file content. Use real newlines in the JSON value; literal \n is also accepted and will be decoded.'}}, 'required': ['path', 'content']}
    let l:write = {'type': 'function', 'function': {'name': 'write_file', 'description': 'Create or fully rewrite a file. Use for new files, large/structural changes, or when more than ~10 lines change. REPLACES the entire file with the content you send. The write is QUEUED — the file is NOT modified until the user approves the change in the sidebar. Returns the resolved path and a byte/line count.', 'parameters': l:write_params}}

    let l:ls_params = {'type': 'object', 'properties': {'path': {'type': 'string', 'description': 'Directory to list. Defaults to the project root. Relative paths use the same rules as read_file.'}}, 'required': []}
    let l:ls = {'type': 'function', 'function': {'name': 'ls', 'description': 'List a directory. Entries ending in "/" are subdirectories. Returns at most a few hundred entries.', 'parameters': l:ls_params}}

    let l:find_params = {'type': 'object', 'properties': {'pattern': {'type': 'string', 'description': 'Glob pattern relative to the project root, e.g. "**/*.py", "src/**/*.go", "scripts/module/*"'}}, 'required': ['pattern']}
    let l:find = {'type': 'function', 'function': {'name': 'find', 'description': 'Find files by glob. Recursive globs need "**". Returns up to 200 matches.', 'parameters': l:find_params}}

    let l:grep_params = {'type': 'object', 'properties': {'pattern': {'type': 'string', 'description': 'Vim regex (use \\V to match literally, \\C for case-sensitive). Plain text is fine and will be treated as a literal substring.'}, 'path': {'type': 'string', 'description': 'Directory to search. Defaults to project root.'}, 'glob': {'type': 'string', 'description': 'File glob to restrict to, e.g. "*.py" or "scripts/module/*". Default "*".'}}, 'required': ['pattern']}
    let l:grep = {'type': 'function', 'function': {'name': 'grep', 'description': 'Grep a Vim regex inside files. Returns file:line:content triples. Stops after 100 matches.', 'parameters': l:grep_params}}

    let l:patch_params = {'type': 'object', 'properties': {'path': {'type': 'string', 'description': 'Path to the file to patch.'}, 'diff': {'type': 'string', 'description': 'A unified diff in diff -u format with @@ ... @@ context markers. Real newlines are required.'}}, 'required': ['path', 'diff']}
    let l:patch = {'type': 'function', 'function': {'name': 'patch', 'description': 'Apply a unified diff to an existing file. Default choice for small-to-medium edits. Put EVERY hunk for a file in ONE patch call — do not send one tool call per change. Hunks are located by their context/removed lines, so stale line numbers, wrong counts in the @@ header, headerless @@, CRLF and BOM are tolerated. The patch composes on any earlier queued change to the same file. If a hunk context does not match, the tool fails; fall back to write_file with the FULL new file content.', 'parameters': l:patch_params}}

    let l:list_buffers_params = {'type': 'object', 'properties': {}, 'required': []}
    let l:list_buffers = {'type': 'function', 'function': {'name': 'list_buffers', 'description': 'List all open Vim buffers by number and name.', 'parameters': l:list_buffers_params}}

    return [l:read, l:write, l:ls, l:find, l:grep, l:patch, l:list_buffers]
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Utility
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_GetContext(line1, line2)
    " Get context from range, or fall back to entire file
    if a:line1 != a:line2
        return join(getline(a:line1, a:line2), "\n")
    endif
    return join(getline(1, '$'), "\n")
endfunction

" Coerce an arbitrary value to a single-line string for display. The API/ACP
" backends can surface an 'error' key whose value is a Dict (e.g. an OpenAI
" error object) rather than a plain string; passing that raw to string ops like
" substitute() throws E731. Dicts/Lists are JSON-encoded; everything else falls
" back to string() so no value format ever breaks the chat log.
function! LLMAgent_ToString(v)
    if type(a:v) == v:t_string
        return a:v
    endif
    if type(a:v) == v:t_dict || type(a:v) == v:t_list
        try
            return json_encode(a:v)
        catch
            return '<unprintable data>'
        endtry
    endif
    return string(a:v)
endfunction

" Replace bytes that are not valid UTF-8 with '?'. The JSON encoder refuses
" invalid UTF-8 (E474 in Neovim), so a tool result that embeds bytes from a
" binary file would kill the whole turn when the conversation is sent back to
" the model. Text in a non-UTF-8 encoding is returned unchanged.
function! LLMAgent_SanitizeText(s)
    if &encoding !=# 'utf-8'
        return a:s
    endif
    " Fast path: the JSON encoder accepts the text unchanged. It rejects
    " bytes that are not valid UTF-8, which is exactly the case to repair.
    try
        call json_encode(a:s)
        return a:s
    catch
    endtry
    let l:out = ''
    let l:i = 0
    let l:n = strlen(a:s)
    while l:i < l:n
        let l:b = char2nr(strpart(a:s, l:i, 1))
        if l:b < 0x80
            let l:out .= strpart(a:s, l:i, 1)
            let l:i += 1
            continue
        endif
        if l:b >= 0xC2 && l:b <= 0xDF
            let l:len = 2
        elseif l:b >= 0xE0 && l:b <= 0xEF
            let l:len = 3
        elseif l:b >= 0xF0 && l:b <= 0xF4
            let l:len = 4
        else
            let l:out .= '?'
            let l:i += 1
            continue
        endif
        if l:i + l:len > l:n
            let l:out .= '?'
            let l:i += 1
            continue
        endif
        let l:ok = 1
        let l:k = 1
        while l:k < l:len
            let l:cb = char2nr(strpart(a:s, l:i + l:k, 1))
            if l:cb < 0x80 || l:cb > 0xBF
                let l:ok = 0
                break
            endif
            let l:k += 1
        endwhile
        if l:ok
            let l:out .= strpart(a:s, l:i, l:len)
            let l:i += l:len
        else
            let l:out .= '?'
            let l:i += 1
        endif
    endwhile
    return l:out
endfunction

" True when the first few lines contain bytes that are not valid UTF-8.
" Used to keep binary files out of the conversation, where the JSON encoder
" would reject them.
function! LLMAgent_LooksBinary(lines)
    if empty(a:lines)
        return 0
    endif
    let l:probe = join(a:lines[0 : min([len(a:lines) - 1, 3])], "\n")
    return l:probe !=# LLMAgent_SanitizeText(l:probe)
endfunction

" Append one JSON-line event to the debug log, if g:llm_agent_debug is on.
" a:event is a dict; we add a timestamp, then serialize. Failures to
" write are swallowed silently — debug logging must never break the agent.
function! LLMAgent_DebugLog(event)
    if !g:llm_agent_debug || empty(g:llm_agent_debug_file)
        return
    endif
    let l:event = copy(a:event)
    let l:event.t = strftime('%Y-%m-%dT%H:%M:%S')
    try
        call writefile([json_encode(l:event)], g:llm_agent_debug_file, 'a')
    catch
        " Swallow — debug logging must not affect the agent.
    endtry
endfunction

" One-line api_request debug event (model, url, counts, full body). Used by
" both the sync and async request paths so the log shape stays identical.
function! LLMAgent_DebugLogApiRequest(body_json, tools)
    if !g:llm_agent_debug || empty(g:llm_agent_debug_file)
        return
    endif
    let l:url = g:llm_agent_api_url . '/chat/completions'
    call LLMAgent_DebugLog({
        \ 'kind': 'api_request',
        \ 'model': g:llm_agent_model,
        \ 'url': l:url,
        \ 'timeout': g:llm_agent_timeout,
        \ 'request_body': LLMAgent_PrettyJson(a:body_json),
        \ 'tools_count': len(a:tools),
        \ })
endfunction

" Debug JSON view: pretty-print a JSON string for human reading.
function! LLMAgent_PrettyJson(s)
    if empty(a:s)
        return ''
    endif
    try
        return json_encode(json_decode(a:s))
    catch
        return a:s
    endtry
endfunction

" Validate the proposed file content for the given path. Returns '' on
" success, or a short error message describing the syntax problem. This is
" a safety net: the LLM often produces syntactically invalid code (e.g.
" shell scripts with multi-line strings that bash can't parse). We only
" check filetypes where a fast, reliable validator exists in the system
" PATH; for everything else, we trust the LLM.
function! LLMAgent_ValidateFileSyntax(path, content)
    if empty(a:content)
        return ''
    endif
    " Decide the filetype from the extension (the LLM probably didn't set
    " filetype on the buffer).
    let l:ext = fnamemodify(a:path, ':e')
    if l:ext ==# 'sh' || l:ext ==# 'bash' || l:ext ==# 'zsh' || l:ext ==# 'ksh'
        if !executable('bash')
            return ''
        endif
        " bash -n parses without executing. We must stage the file in a
        " temp location (it isn't on disk yet) and feed the content via
        " stdin redirection, since bash -n requires a real file.
        let l:tmp = tempname() . '.' . l:ext
        try
            call writefile(split(a:content, "\n", 1), l:tmp)
        catch
            return ''
        endtry
        let l:out = system('bash -n ' . shellescape(l:tmp) . ' 2>&1')
        call delete(l:tmp)
        if v:shell_error != 0
            " Trim the noisy temp-file path from the error.
            let l:out = substitute(l:out, escape(l:tmp, '/\') . ': ', '', 'g')
            " Strip leading "line N: " prefixes that bash emits, since
            " they're noise; the message we keep is the actual reason.
            let l:lines = split(l:out, "\n")
            " Find the first line with the word "syntax error" / "unexpected".
            let l:short = ''
            for l:line in l:lines
                if l:line =~? 'syntax error\|unexpected'
                    let l:short = l:line
                    break
                endif
            endfor
            if empty(l:short)
                let l:short = l:lines[0]
            endif
            return l:short
        endif
        return ''
    elseif l:ext ==# 'py'
        if !executable('python3')
            return ''
        endif
        let l:tmp = tempname() . '.py'
        try
            call writefile(split(a:content, "\n", 1), l:tmp)
        catch
            return ''
        endtry
        let l:out = system('python3 -m py_compile ' . shellescape(l:tmp) . ' 2>&1')
        call delete(l:tmp)
        if v:shell_error != 0
            let l:out = substitute(l:out, '\s*\^+\s*$', '', '')
            let l:out = substitute(l:out, escape(l:tmp, '/\') . ':', 'line', 'g')
            return l:out
        endif
        return ''
    elseif l:ext ==# 'lua' || l:ext ==# 'json'
        " JSON has a built-in validator in vim via json_decode.
        if l:ext ==# 'json'
            try
                call json_decode(a:content)
            catch
                return 'JSON parse error: ' . v:exception
            endtry
        endif
        " Lua: skip (no reliable validator without `luac`).
    endif
    return ''
endfunction

" Latest pending (queued, not yet approved) content for a:path, or v:null when
" the path has no queued write. Writes to one path are coalesced, so the last
" entry holds the current pending state.
function! LLMAgent_PendingContent(path)
    for l:entry in s:llm_agent_write_list
        if l:entry['path'] ==# a:path
            return l:entry['content']
        endif
    endfor
    return v:null
endfunction

" Lines of a:path as the model sees them: the pending queued content when one
" exists, otherwise the file on disk. A second edit in the same turn composes
" on the earlier queued write instead of the stale disk copy.
function! LLMAgent_CurrentLines(path)
    let l:pending = LLMAgent_PendingContent(a:path)
    if type(l:pending) == type('')
        return split(l:pending, "\n")
    endif
    return readfile(a:path)
endfunction

" Queue a write for the user's approval, after syntax-validating the
" content. Returns '' on success (and adds the entry to
" s:llm_agent_write_list). On failure returns an error message; the
" entry is NOT added. A second write to the same path replaces the earlier
" pending entry: both carry full file content, so applying them in order
" would let the second overwrite the first.
function! LLMAgent_QueueWrite(path, content)
    let l:syntax_err = LLMAgent_ValidateFileSyntax(a:path, a:content)
    if !empty(l:syntax_err)
        return 'syntax check failed for ' . a:path . ': ' . l:syntax_err . '  The file was NOT queued. Fix the syntax and call write_file again.'
    endif
    let l:queued = 0
    for l:entry in s:llm_agent_write_list
        if l:entry['path'] ==# a:path
            let l:entry['content'] = a:content
            let l:queued = 1
            break
        endif
    endfor
    if !l:queued
        call add(s:llm_agent_write_list, {'path': a:path, 'content': a:content})
    endif
    " A successful write means the LLM gave up on patch for this file.
    if has_key(s:llm_agent_patch_fails, a:path)
        call remove(s:llm_agent_patch_fails, a:path)
    endif
    if has_key(s:llm_agent_patch_fail_diffs, a:path)
        call remove(s:llm_agent_patch_fail_diffs, a:path)
    endif
    return ''
endfunction

" Translate a curl exit code into a short, actionable hint. Currently
" only handles exit 28 (timeout); other exit codes pass through with the
" raw exit number so the user can look them up in `man curl`.
function! LLMAgent_CurlExitHint(exit_code)
    if a:exit_code == 0
        return ''
    endif
    if a:exit_code == 28
        return 'Operation timed out after g:llm_agent_timeout=' . g:llm_agent_timeout . 's. The model is too slow for this timeout — increase g:llm_agent_timeout (e.g. `let g:llm_agent_timeout = 180`) and rerun. The pending turn is dropped; rerun :LLMAgent / :LLMAsk to retry.'
    endif
    return ''
endfunction

" Decode JSON-style escape sequences that the LLM might leave literal in
" string arguments. Most commonly this is \n, \t, \r, \" and \\. We only
" do this when the string has actual backslashes — pure text is returned
" unchanged.
function! LLMAgent_DecodeEscapes(s)
    if stridx(a:s, '\') < 0
        return a:s
    endif
    let l:out = a:s
    let l:out = substitute(l:out, '\\n',  "\n", 'g')
    let l:out = substitute(l:out, '\\t',  "\t", 'g')
    let l:out = substitute(l:out, '\\r',  "\r", 'g')
    let l:out = substitute(l:out, '\\"',  '"',  'g')
    let l:out = substitute(l:out, '\\\\', '\', 'g')
    return l:out
endfunction

" Directory the tools resolve relative paths against:
"   1. The working buffer's directory, if pinned and on disk.
"   2. The current buffer's directory.
"   3. The cwd.
function! LLMAgent_WorkingDir()
    if exists('s:llm_agent_working_buf') && bufexists(s:llm_agent_working_buf)
        let l:base = fnamemodify(bufname(s:llm_agent_working_buf), ':p:h')
        if !empty(l:base) && isdirectory(l:base)
            return l:base
        endif
    endif
    let l:base = expand('%:p:h')
    if !empty(l:base) && isdirectory(l:base)
        return l:base
    endif
    return getcwd()
endfunction

" Git toplevel of the working directory, or '' when not in a repository.
function! LLMAgent_ProjectRoot()
    let l:root = system('git -C ' . shellescape(LLMAgent_WorkingDir()) . ' rev-parse --show-toplevel 2>/dev/null')
    let l:root = substitute(l:root, '\n\+$', '', '')
    if v:shell_error != 0 || empty(l:root)
        return ''
    endif
    return l:root
endfunction

" Resolve a path the LLM gives us. Absolute paths and ~/-paths are returned
" as-is. For a relative path, a path with a directory component (e.g.
" "scripts/module/foo.vim") is tried against the git root first — the system
" prompt names files git-root-relative — while a bare name is tried next to
" the working buffer first. The remaining base dirs and the cwd follow; the
" first candidate that exists wins, and the first base dir is used for a file
" that does not exist yet. A path that resolves above the project root is
" returned unchanged but the caller is expected to reject it (security check).
function! LLMAgent_ResolveToolPath(raw_path)
    if empty(a:raw_path)
        return ''
    endif
    if a:raw_path[0] ==# '/'
        return simplify(a:raw_path)
    endif
    if a:raw_path[0] ==# '~'
        return simplify(fnamemodify(a:raw_path, ':p'))
    endif
    let l:dirs = [LLMAgent_WorkingDir(), LLMAgent_ProjectRoot(), getcwd()]
    if stridx(a:raw_path, '/') >= 0
        let l:dirs = [LLMAgent_ProjectRoot(), LLMAgent_WorkingDir(), getcwd()]
    endif
    let l:candidates = []
    for l:dir in l:dirs
        if empty(l:dir)
            continue
        endif
        let l:candidate = simplify(l:dir . '/' . a:raw_path)
        if index(l:candidates, l:candidate) < 0
            call add(l:candidates, l:candidate)
        endif
    endfor
    for l:candidate in l:candidates
        if filereadable(l:candidate) || isdirectory(l:candidate)
            return l:candidate
        endif
    endfor
    return l:candidates[0]
endfunction

" True if a:path (already absolute and simplified) lives above the
" project root. Used to refuse parent-traversal after path resolution.
" The project root comes from `git -C <a:path>` when a:path is inside a
" repo (falls back to cwd otherwise). Note we pass the file's DIRECTORY,
" not the file itself: `git -C <file>` fails with "Not a directory" even
" when the file is inside a repo, which used to make the check fall back
" to cwd and wrongly refuse files outside the cwd.
function! LLMAgent_IsOutsideProject(path)
    if a:path =~ '^\.\.'
        return 1
    endif
    if a:path !~ '^/'
        " Relative — caller should have resolved this; treat as unsafe.
        return 1
    endif
    " Prefer the file's own directory; when it isn't a directory (or the
    " file was deleted), fall back to its parent via fnamemodify.
    let l:probe = isdirectory(a:path) ? a:path : fnamemodify(a:path, ':h')
    let l:root = system('git -C ' . shellescape(l:probe) . ' rev-parse --show-toplevel 2>/dev/null')
    let l:root = substitute(l:root, '\n\+$', '', '')
    if v:shell_error != 0 || empty(l:root)
        " No git repo. Fall back to cwd as the project root.
        let l:root = getcwd()
    endif
    " A path is inside the project if it starts with l:root + '/'.
    return stridx(a:path . '/', l:root . '/') != 0
endfunction

" Resolve a buffer number to a project-relative path string, or '' if the
" buffer is unnamed / part of the agent's own UI. Mirrors the relative-path
" logic in LLMAgent_GetFileContext so the two stay in sync.
function! LLMAgent_ResolveBufPath(bufnr)
    if !bufexists(a:bufnr)
        return ''
    endif
    let l:abs = fnamemodify(bufname(a:bufnr), ':p')
    if empty(l:abs) || l:abs =~ 'LLMAgent-'
        return ''
    endif
    let l:git_root = system('git -C ' . shellescape(fnamemodify(l:abs, ':h')) . ' rev-parse --show-toplevel 2>/dev/null')
    let l:git_root = substitute(l:git_root, '\n\+$', '', '')
    if v:shell_error == 0 && !empty(l:git_root)
        return substitute(l:abs, '^' . escape(l:git_root, '.\') . '/', '', '')
    endif
    return fnamemodify(l:abs, ':.')
endfunction

" Build a structured location block the LLM can reliably parse. Tells the
" model: which file, what range (with absolute line numbers), and the
" selected text (or 'no selection' if a:line1==a:line2==0). A few lines of
" surrounding context are included so the LLM can reason about braces,
" indentation, etc. without an extra read_file round-trip.
"
" a:mode values:
"   'visual'  - line1/line2 came from a visual selection (text included)
"   'range'   - line1/line2 came from :line1,line2 (text included)
"   'cursor'  - single line / no range; just file + line + 5 lines of context
"   'none'    - file only, no line info
function! LLMAgent_BuildLocationContext(bufnr, line1, line2, mode)
    let l:rel = LLMAgent_ResolveBufPath(a:bufnr)
    if empty(l:rel)
        return ''
    endif
    let l:ft = getbufvar(a:bufnr, '&filetype')
    let l:header = 'File: ' . l:rel
    if !empty(l:ft)
        let l:header .= ' (' . l:ft . ')'
    endif

    if a:mode == 'none' || (a:line1 == 0 && a:line2 == 0)
        return l:header
    endif

    if a:mode == 'cursor' || a:line1 == a:line2
        let l:line = a:line1
        let l:lo = max([1, l:line - 2])
        " Over-fetch and let getbufline return what exists. Vim pads missing
        " line numbers with empty strings, so we drop trailing empties.
        let l:hi = l:line + 2
        let l:lines = getbufline(a:bufnr, l:lo, l:hi)
        let l:snippet = []
        for l:i in range(len(l:lines))
            let l:n = l:lo + l:i
            if empty(l:lines[l:i]) && l:n > l:line
                " Trailing empty padding from getbufline past EOF
                break
            endif
            let l:marker = (l:n == l:line) ? '>' : ' '
            call add(l:snippet, printf('%s %4d| %s', l:marker, l:n, l:lines[l:i]))
        endfor
        let l:body = l:header . "\nLine: " . l:line . "\nContext:" . "\n```" . "\n" . join(l:snippet, "\n") . "\n```"
        return l:body
    endif

    " Range / visual mode: line1..line2 with their actual content
    let l:lo = max([1, a:line1])
    let l:hi = a:line2
    let l:lines = getbufline(a:bufnr, l:lo, l:hi)
    let l:snippet = []
    for l:i in range(len(l:lines))
        let l:n = l:lo + l:i
        if empty(l:lines[l:i]) && l:n > a:line1
            " Trailing empty padding from getbufline past EOF
            break
        endif
        call add(l:snippet, printf('  %4d| %s', l:n, l:lines[l:i]))
    endfor
    let l:body = l:header . "\nRange: lines " . l:lo . '-' . l:hi . "\nSelection:" . "\n```" . "\n" . join(l:snippet, "\n") . "\n```"
    return l:body
endfunction

" Capture the user's last visual selection AND its exact line range. Returns
" a dict with keys: text, line1, line2, mode. mode is one of:
"   'visual'  - we are currently in visual mode
"   'range'   - not in visual now, but the '< '> marks point at a
"               previous visual selection
"   'none'    - no selection information is available
" line1/line2 are 0 when mode == 'none'.
" Always restores the unnamed register.
function! LLMAgent_CaptureSelection()
    let l:save_reg = @"
    let l:save_regtype = getregtype('"')
    try
        " Path 1: we're currently in visual mode (rare for command invocation,
        " but happens with operator-pending mappings and :normal tricks).
        if mode() ==# 'v' || mode() ==# 'V' || mode() ==# "\<C-V>"
            let l:line1 = line('v')
            let l:line2 = line('.')
            if l:line2 < l:line1
                let [l:line1, l:line2] = [l:line2, l:line1]
            endif
            normal! gv"xy
            return {'text': @x, 'line1': l:line1, 'line2': l:line2, 'mode': 'visual'}
        endif

        " Path 2: invoked from a :command. Vim exits visual mode before the
        " command runs, but the '< '> marks still describe the last visual
        " selection. If those marks are set to valid lines in the current
        " buffer (or to lines we can re-yank), re-yank the text and return
        " the range. The '<' and '>' marks track per-buffer, so a stale
        " selection from a different buffer is harmless — those marks
        " are simply unset (line() returns 0) in the new buffer.
        let l:start_mark = line("'<")
        let l:end_mark = line("'>")
        if l:start_mark > 0 && l:end_mark > 0
            let l:line1 = min([l:start_mark, l:end_mark])
            let l:line2 = max([l:start_mark, l:end_mark])
            " Sanity: marks must be inside the current buffer's line range.
            let l:last_line = line('$')
            if l:line1 >= 1 && l:line2 <= l:last_line
                silent execute 'normal! ' . l:line1 . 'GV' . l:line2 . 'G"xy'
                if !empty(@x)
                    return {'text': @x, 'line1': l:line1, 'line2': l:line2, 'mode': 'range'}
                endif
            endif
        endif

        return {'text': '', 'line1': 0, 'line2': 0, 'mode': 'none'}
    finally
        let @" = l:save_reg
        call setreg('"', l:save_reg, l:save_regtype)
    endtry
endfunction

" Reset all in-memory agent conversation state. The sidebar display buffer is
" not touched (use :LLMClear for that). Safe to call when state is unset.
function! LLMAgent_Reset()
    let s:llm_agent_messages = []
    let s:llm_agent_write_list = []
    let s:llm_agent_response_text = ''
    let s:llm_agent_patch_fails = {}
    let s:llm_agent_patch_fail_diffs = {}
    let s:llm_agent_read_files = {}
    let s:acp_response_text = ''
    let s:acp_write_list = []
    let s:acp_turn_error = ''
    call LLMAgent_StopSpinner()
    if exists('s:llm_agent_working_buf')
        unlet s:llm_agent_working_buf
    endif
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - System Prompt
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_GetSystemPrompt()
    if !empty(g:llm_agent_system_prompt)
        return g:llm_agent_system_prompt
    endif
    return get(s:llm_agent_roles, s:llm_agent_current, s:llm_agent_roles['assistant'])
endfunction

function! LLMAgent_GetFileContext()
    " Use saved working buffer if available (set before sidebar opens)
    if exists('s:llm_agent_working_buf') && bufexists(s:llm_agent_working_buf)
        let l:buf = s:llm_agent_working_buf
        let l:buf_path = fnamemodify(bufname(l:buf), ':p')
    else
        let l:buf = bufnr('%')
        let l:buf_path = expand('%:p')
    endif
    if empty(l:buf_path) || l:buf_path =~ 'LLMAgent-'
        return ''
    endif
    let l:info = ''
    " Try git-root relative path first
    let l:git_root = system('git -C ' . shellescape(fnamemodify(l:buf_path, ':h')) . ' rev-parse --show-toplevel 2>/dev/null')
    let l:git_root = substitute(l:git_root, '\n\+$', '', '')
    if v:shell_error == 0 && !empty(l:git_root)
        let l:rel = fnamemodify(l:buf_path, ':p')
        let l:rel = substitute(l:rel, '^' . escape(l:git_root, '.\') . '/', '', '')
    else
        let l:rel = fnamemodify(l:buf_path, ':.')
    endif
    let l:info .= 'Working on file: ' . l:rel
    let l:ft = getbufvar(l:buf, '&filetype')
    if !empty(l:ft)
        let l:info .= ' (' . l:ft . ')'
    endif
    return l:info
endfunction

" Build the system prompt used by both API and ACP backends. It bundles the
" base system prompt, the current file's context, and the tool-use rules the
" agent must follow.
function! LLMAgent_GetAgentSystemPrompt()
    let l:prompt = LLMAgent_GetSystemPrompt()
    let l:file_ctx = LLMAgent_GetFileContext()
    if !empty(l:file_ctx)
        let l:prompt .= "\n\n" . l:file_ctx
    endif
    " If a working buffer is pinned (e.g. user opened :LLMAgent from inside
    " a source file), include its path / filetype so the LLM can target it
    " with read_file / write_file even if the user doesn't mention it again.
    if exists('s:llm_agent_working_buf') && bufexists(s:llm_agent_working_buf)
        let l:loc = LLMAgent_BuildLocationContext(s:llm_agent_working_buf, 0, 0, 'none')
        if !empty(l:loc)
            let l:prompt .= "\n\nActive buffer:\n" . l:loc
        endif
    endif
    " If the LLM has been failing at patch on a path, scold it loudly.
    if !empty(s:llm_agent_patch_fails)
        let l:warn = "\n\nPATCH FAILURES THIS SESSION (use write_file for these):"
        for l:p in keys(s:llm_agent_patch_fails)
            let l:warn .= "\n- " . l:p . " failed " . s:llm_agent_patch_fails[l:p] . " time(s)"
        endfor
        let l:warn .= "\nFor each: call read_file, then call write_file with the COMPLETE new content. Do NOT call patch again on these."
        let l:prompt .= l:warn
    endif
    let l:rules = "\n\nWORKFLOW (follow this order):"
    let l:rules .= "\n1. Before patch or write_file, call read_file on the target file in this conversation (skip it only if you already read it and the file has not changed). You cannot patch or rewrite a file you have not read."
    let l:rules .= "\n2. Read only what you need: pass start_line and end_line around the edit. A full read of a large file is truncated and wastes a round."
    let l:rules .= "\n3. Prefer patch for small-to-medium edits. Put EVERY hunk for a file in ONE patch call — do not send one tool call per change. Hunks are located by their context/removed lines, so stale line numbers, wrong counts, headerless @@, CRLF and BOM are tolerated. A patch composes on any earlier queued change to the same file."
    let l:rules .= "\n4. Use write_file for LARGE or STRUCTURAL changes: new files, rewriting most of a file, refactor / restructure / reformat, or when more than ~10 lines change. write_file REPLACES the entire file with what you send — never send only the changed lines (that destroys the rest). Always send every line of the new file, including unchanged ones."
    let l:rules .= "\n5. A successful patch or write_file is QUEUED for the user's approval and is already recorded. Do NOT re-read the file or call any tool to verify it; finish with a short 1-3 sentence text summary instead. Do not include code blocks."
    let l:rules .= "\n6. If patch fails once, call read_file on the changed lines, then call write_file with the full file. Do NOT retry patch with a guess."
    let l:rules .= "\n7. To find files, use find with a glob (e.g. '**/*.py'). To search, use grep with a regex. To list a directory, use ls."
    let l:rules .= "\n8. Never put code in your text response — always modify files via tools."
    let l:rules .= "\n9. Stop calling tools as soon as the task is done. Do not call tools just to confirm what you already know."
    let l:rules .= "\n\nRESPONSE FORMATTING RULES:"
    let l:rules .= "\n- Sidebar is narrow. Use short sentences, blank lines between them, and simple ## or - markdown only."
    let l:rules .= "\n- Do NOT use markdown tables (the sidebar renders them poorly). Use bullet lists instead."
    let l:rules .= "\n- Do NOT repeat the user's question or paste the file contents back at them."
    let l:rules .= "\n- Reference files by path, e.g. 'updated scripts/module/LLMAgent.vim', not by quoting full contents."
    let l:rules .= "\n\nTOOL CALL FORMAT:"
    let l:rules .= "\n- Each tool call's arguments MUST be a single valid JSON object."
    let l:rules .= "\n- No markdown, no code fences, no prose, no comments, and no trailing commas inside the arguments JSON. Use the exact parameter names the tool defines."
    let l:rules .= "\n- Call the smallest set of tools that gets the job done. Do not call a tool you do not need. You may re-read a file if it may have changed since you last read it (e.g. the user edited it), but avoid unnecessary re-reads."
    return l:prompt . l:rules
endfunction

" Return a copy of a:messages whose leading system message is rebuilt from
" the current file context. The focused file can change between turns, so
" the "Working on file" / "Active buffer" block must not stay frozen at
" conversation start; every turn reads it again. Non-system histories get a
" system message prepended. An empty history is returned unchanged.
function! LLMAgent_FreshSystemMessages(messages)
    if empty(a:messages)
        return a:messages
    endif
    let l:msgs = copy(a:messages)
    let l:sys = {'role': 'system', 'content': LLMAgent_GetAgentSystemPrompt()}
    if l:msgs[0]['role'] ==# 'system'
        let l:msgs[0] = l:sys
    else
        call insert(l:msgs, l:sys)
    endif
    return l:msgs
endfunction

" Shrink old tool results before the next request. Tool results are the bulk
" of the history: every read_file of a large file stays in the conversation
" and is re-sent on every round. Two rules, each replacing a stale result
" with a one-line stub:
"   1. Results from assistant tool rounds older than
"      g:llm_agent_history_keep_rounds (at least one round is always kept).
"   2. A full-file read_file result superseded by a later full-file read of
"      the same path that did not fail. A partial-range read never supersedes
"      an earlier read, since it does not carry the earlier content.
" When a read_file result is stubbed and no other read of that path remains
" in the history, the read-before-modify allowance for the path is revoked so
" the model has to read it again before editing.
" Returns a new list; the input list is not modified.
function! LLMAgent_CompactHistory(messages)
    if empty(a:messages)
        return a:messages
    endif
    " Map each tool_call id to the tool's name, path, round and whether it is
    " a full-file read_file (no start_line/end_line).
    let l:calls = {}
    let l:round = 0
    for l:msg in a:messages
        if get(l:msg, 'role', '') !=# 'assistant'
            continue
        endif
        let l:tool_calls = get(l:msg, 'tool_calls', [])
        if empty(l:tool_calls)
            continue
        endif
        let l:round += 1
        for l:call in l:tool_calls
            let l:fn = get(l:call, 'function', {})
            let l:name = get(l:fn, 'name', '')
            let l:path = ''
            let l:full = 0
            if l:name ==# 'read_file'
                let l:parsed = LLMAgent_ParseToolArgs(get(l:fn, 'arguments', ''))
                let l:args = get(l:parsed, 'args', {})
                let l:path = get(l:args, 'path', '')
                let l:full = get(l:args, 'start_line', 0) <= 0 && get(l:args, 'end_line', 0) <= 0
            endif
            let l:calls[get(l:call, 'id', '')] = {
                        \ 'name': l:name,
                        \ 'path': l:path,
                        \ 'full': l:full,
                        \ 'round': l:round,
                        \ }
        endfor
    endfor
    " Index of the last successful full-file read_file result per path.
    let l:last_full_read = {}
    let l:i = 0
    for l:msg in a:messages
        if get(l:msg, 'role', '') ==# 'tool'
            let l:info = get(l:calls, get(l:msg, 'tool_call_id', ''), {})
            if get(l:info, 'name', '') ==# 'read_file' && get(l:info, 'full', 0)
                        \ && stridx(get(l:msg, 'content', ''), '[TOOL_ERROR') != 0
                let l:last_full_read[get(l:info, 'path', '')] = l:i
            endif
        endif
        let l:i += 1
    endfor
    let l:cutoff = l:round - max([1, g:llm_agent_history_keep_rounds])
    let l:out = []
    let l:kept_reads = {}
    let l:stubbed_reads = {}
    let l:i = 0
    for l:msg in a:messages
        if get(l:msg, 'role', '') !=# 'tool'
            call add(l:out, l:msg)
            let l:i += 1
            continue
        endif
        " Unknown tool_call ids are never treated as old.
        let l:info = get(l:calls, get(l:msg, 'tool_call_id', ''), {})
        let l:name = get(l:info, 'name', '')
        let l:path = get(l:info, 'path', '')
        let l:old = get(l:info, 'round', l:round + 1) <= l:cutoff
        let l:content = get(l:msg, 'content', '')
        let l:superseded = l:name ==# 'read_file' && get(l:info, 'full', 0)
                    \ && stridx(l:content, '[TOOL_ERROR') != 0
                    \ && get(l:last_full_read, l:path, -1) != l:i
        if (l:old || l:superseded) && len(l:content) > s:llm_agent_compact_min_chars
            let l:copy = copy(l:msg)
            if l:old
                let l:copy['content'] = '[earlier tool result omitted: ' . l:name
                            \ . (empty(l:path) ? '' : ' ' . l:path) . ']'
            else
                let l:copy['content'] = '[superseded by a newer read_file of ' . l:path . ']'
            endif
            call add(l:out, l:copy)
            if l:name ==# 'read_file'
                let l:stubbed_reads[l:path] = 1
            endif
        else
            call add(l:out, l:msg)
            if l:name ==# 'read_file'
                let l:kept_reads[l:path] = 1
            endif
        endif
        let l:i += 1
    endfor
    for l:path in keys(l:stubbed_reads)
        if !has_key(l:kept_reads, l:path) && has_key(s:llm_agent_read_files, l:path)
            call remove(s:llm_agent_read_files, l:path)
        endif
    endfor
    return l:out
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Backend
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" Build the JSON body for a chat-completion request. a:tools is a list of
" tool definitions (omit / pass [] for a plain text completion).
function! LLMAgent_APIRequestBody(messages, tools)
    let l:body = {'model': g:llm_agent_model, 'messages': a:messages}
    if !empty(a:tools)
        let l:body['tools'] = a:tools
    endif
    return l:body
endfunction

" Build the curl command that POSTs a:bodyfile to the chat endpoint. When
" a:outfile is empty the response goes to stdout (used by the blocking
" LLMAgent_CallAPI); otherwise it is written to a:outfile (-o).
function! LLMAgent_BuildCurlCmd(bodyfile, outfile)
    let l:url = g:llm_agent_api_url . '/chat/completions'
    let l:curl_cmd = 'curl -s -m ' . g:llm_agent_timeout
    if !empty(g:llm_agent_api_key)
        let l:curl_cmd .= ' -H "Authorization: Bearer ' . g:llm_agent_api_key . '"'
    endif
    let l:curl_cmd .= ' -H "Content-Type: application/json"'
    let l:curl_cmd .= ' -d @' . shellescape(a:bodyfile)
    if !empty(a:outfile)
        let l:curl_cmd .= ' -o ' . shellescape(a:outfile)
    endif
    let l:curl_cmd .= ' ' . shellescape(l:url)
    return l:curl_cmd
endfunction

" Issue one chat-completion request against the configured API and return the
" decoded response as a dict, or {'error': '...'} on transport / parse errors.
" This is the synchronous path: system() blocks, but it works everywhere and
" is used as the fallback when background jobs are unavailable.
function! LLMAgent_CallAPI(messages, ...)
    let l:tools = (a:0 > 0 && type(a:1) == type([])) ? a:1 : []
    try
        let l:body_json = json_encode(LLMAgent_APIRequestBody(a:messages, l:tools))
    catch
        return {'error': 'Could not encode the conversation as JSON (' . v:exception . '). The history contains text that is not valid UTF-8. Run :LLMChatReset to start a fresh conversation.'}
    endtry
    let l:tmpfile = tempname()
    call writefile([l:body_json], l:tmpfile)
    call LLMAgent_DebugLogApiRequest(l:body_json, l:tools)

    let l:curl_cmd = LLMAgent_BuildCurlCmd(l:tmpfile, '')
    let l:response = system(l:curl_cmd)
    call delete(l:tmpfile)

    let l:data = {}
    if v:shell_error != 0
        let l:data = {'error': LLMAgent_CurlError(v:shell_error, l:response)}
    else
        let l:parsed = LLMAgent_ParseCompletion(l:response)
        let l:data = (has_key(l:parsed, 'error')) ? l:parsed : l:parsed['data']
    endif
    call LLMAgent_DebugLog({'kind': 'api_response', 'body': LLMAgent_PrettyJson(l:response), 'error': get(l:data, 'error', '')})
    return l:data
endfunction

" Async, non-blocking version of LLMAgent_CallAPI. Launches curl as a
" background job that writes the response body to a temp file (-o) and
" stderr to another (2>); LLMAgent_OnAPIExit parses the result and invokes
" Callback (a Funcref) with the same dict LLMAgent_CallAPI returns.
" Falls back to the blocking LLMAgent_CallAPI when jobs are unavailable —
" identical results, it just freezes Vim while the request runs.
function! LLMAgent_APIRequestAsync(messages, tools_opt, Callback)
    " Refuse to overlap a request already in flight; the entry points guard
    " too, but this is the last line of defense for shared script state.
    if s:llm_agent_api_job isnot v:null && LLMAgent_JobRunning(s:llm_agent_api_job)
        call call(a:Callback, [{'error': 'an API request is already in flight; use :LLMStop to cancel'}])
        return
    endif

    let l:tools = (type(a:tools_opt) == type([])) ? a:tools_opt : []
    try
        let l:body_json = json_encode(LLMAgent_APIRequestBody(a:messages, l:tools))
    catch
        call call(a:Callback, [{'error': 'Could not encode the conversation as JSON (' . v:exception . '). The history contains text that is not valid UTF-8. Run :LLMChatReset to start a fresh conversation.'}])
        return
    endtry
    let l:bodyfile = tempname()
    call writefile([l:body_json], l:bodyfile)
    call LLMAgent_DebugLogApiRequest(l:body_json, l:tools)

    let l:outfile = tempname()
    let l:errfile = tempname()
    " Run via a shell so the 2> redirect works under both jobstart (string
    " command) and job_start (string command).
    let l:shell_cmd = LLMAgent_BuildCurlCmd(l:bodyfile, l:outfile) . ' 2> ' . shellescape(l:errfile)

    " Stash state for the exit callback.
    let s:llm_agent_api_cb = a:Callback
    let s:llm_agent_api_outfile = l:outfile
    let s:llm_agent_api_errfile = l:errfile
    let s:llm_agent_api_bodyfile = l:bodyfile

    let l:job = LLMAgent_JobStart(l:shell_cmd, function('LLMAgent_OnAPIExit'))
    if l:job is v:null
        " No job support: clean up and run the blocking request instead.
        call LLMAgent_APIClearJobState()
        let l:data = LLMAgent_CallAPI(a:messages, l:tools)
        call call(a:Callback, [l:data])
        return
    endif
    let s:llm_agent_api_job = l:job
endfunction

" Clear the async request state and delete its temp files.
function! LLMAgent_APIClearJobState()
    for l:key in ['outfile', 'errfile', 'bodyfile']
        let l:f = s:llm_agent_api_{l:key}
        if !empty(l:f) | call delete(l:f) | endif
        let s:llm_agent_api_{l:key} = ''
    endfor
    let s:llm_agent_api_job = v:null
    let s:llm_agent_api_cb = ''
endfunction

" Build the same error dict LLMAgent_CallAPI / LLMAgent_OnAPIExit use for a
" curl failure, so sync and async paths report problems identically.
function! LLMAgent_CurlError(exit_code, stderr)
    let l:hint = LLMAgent_CurlExitHint(a:exit_code)
    let l:msg = 'curl failed (exit ' . a:exit_code . ')'
    if !empty(a:stderr)
        let l:msg .= ': ' . substitute(a:stderr, '\n\+$', '', '')
    endif
    if !empty(l:hint)
        let l:msg .= '  ' . l:hint
    endif
    return l:msg
endfunction

" Decode a chat-completion response body. Returns {'data': <dict>} or
" {'error': '...'} when the body is not valid JSON.
function! LLMAgent_ParseCompletion(response)
    try
        let l:data = json_decode(a:response)
        if type(l:data) != type({})
            throw 'not an object'
        endif
        return {'data': l:data}
    catch
        call LLMAgent_DebugLog({'kind': 'api_error', 'stage': 'json_decode', 'body': strpart(a:response, 0, 4000)})
        return {'error': 'Failed to parse JSON response'}
    endtry
endfunction

" Job exit callback (nvim: on_exit(job_id, exit_code, event); vim:
" exit_cb(job, status)). Reads the response file, builds the same dict
" LLMAgent_CallAPI returns, and invokes the stashed callback. Then clears
" job state so a new turn can start.
function! LLMAgent_OnAPIExit(...)
    " a:1 = job id / job handle, a:2 = exit code. If the request was already
    " cancelled by LLMAgent_Stop before this callback fired, state is empty:
    " bail out, there is nothing to read or delete.
    if empty(s:llm_agent_api_cb) && empty(s:llm_agent_api_outfile)
        let s:llm_agent_api_job = v:null
        return
    endif
    let l:Cb = s:llm_agent_api_cb
    let l:exit_code = a:2

    " Read what curl left on disk BEFORE cleaning up: APIClearJobState()
    " deletes the temp files, so they must be consumed first.
    if l:exit_code != 0
        let l:err = filereadable(s:llm_agent_api_errfile) ? join(readfile(s:llm_agent_api_errfile), "\n") : ''
        call LLMAgent_DebugLog({'kind': 'api_error', 'stage': 'curl', 'exit': l:exit_code, 'stderr': strpart(l:err, 0, 2000)})
        call LLMAgent_APIClearJobState()
        call call(l:Cb, [{'error': LLMAgent_CurlError(l:exit_code, l:err)}])
        return
    endif

    let l:response = filereadable(s:llm_agent_api_outfile) ? join(readfile(s:llm_agent_api_outfile), "\n") : ''
    call LLMAgent_APIClearJobState()

    let l:parsed = LLMAgent_ParseCompletion(l:response)
    call LLMAgent_DebugLog({'kind': 'api_response', 'body': LLMAgent_PrettyJson(l:response), 'error': get(l:parsed, 'error', '')})
    call call(l:Cb, [(has_key(l:parsed, 'error')) ? l:parsed : l:parsed['data']])
endfunction

" One-shot query via the ACP backend, used by the single-shot commands
" (:LLMAsk/:LLMAskExplain/write/fix/refactor). Starts a FRESH session for
" this query, sends the prompt, and invokes a:Callback with the response in
" the shape callers expect: {'content': ...} or {'error': ...}. A fresh
" session per call keeps single-shot queries stateless (matching the old
" single-shot behavior) so they neither pollute nor inherit the agent loop's
" session context. Async: Vim stays responsive while the agent thinks.
function! LLMAgent_ACPOneShot(prompt, Callback)
    if !LLMAgent_EnsureACP()
        call call(a:Callback, [{'error': 'Failed to start ACP process'}])
        return
    endif
    let s:acp_mode = 'oneshot'
    let s:acp_prompt_text = a:prompt
    let s:acp_oneshot_cb = a:Callback
    call LLMAgent_BeginThinking()
    call LLMAgent_ACPInitialize(function('LLMAgent_ACPOneShotOnInit'))
endfunction

" Async continuation for the one-shot path: initialize done, then create a
" fresh session. a:res is the initialize result dict, or v:null on error.
function! LLMAgent_ACPOneShotOnInit(res)
    if a:res is v:null
        call call(s:acp_oneshot_cb, [{'error': 'Failed to initialize ACP session'}])
        return
    endif
    " Force a fresh session for this query.
    let s:acp_session_id = ''
    call LLMAgent_ACPSessionNew(function('LLMAgent_ACPOneShotOnSessionNew'))
endfunction

" Async continuation for the one-shot path: session created, then send the
" prompt turn. a:res is the session/new result dict, or v:null on error.
function! LLMAgent_ACPOneShotOnSessionNew(res)
    if a:res is v:null
        call call(s:acp_oneshot_cb, [{'error': 'Failed to create ACP session'}])
        return
    endif
    call LLMAgent_ACPSendPrompt([{'type': 'text', 'text': s:acp_prompt_text}], function('LLMAgent_ACPOneShotOnPrompt'))
endfunction

" Async continuation for the one-shot path: prompt resolved. Deliver the
" result to the caller's callback and reset per-turn state.
function! LLMAgent_ACPOneShotOnPrompt(res)
    call LLMAgent_StopSpinner()
    let l:Cb = s:acp_oneshot_cb
    let s:acp_oneshot_cb = ''
    if a:res is v:null
        call call(l:Cb, [{'error': empty(s:acp_turn_error) ? 'ACP session/prompt failed' : s:acp_turn_error}])
    else
        call call(l:Cb, [{'content': s:acp_response_text}])
    endif
    " Reset per-turn state and drop the session so the next call starts fresh.
    let s:acp_response_text = ''
    let s:acp_turn_error = ''
    let s:acp_session_id = ''
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - ACP Process Management
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" Returns 1 if the ACP job is active, 0 otherwise. Nvim stores a channel id
" (number) in s:acp_job_id, but Vim stores a Job object, so a direct `> 0`
" comparison throws E910 ("Using a Job as a Number") under Vim. Use this
" helper for every "is the process alive?" check so both editors work.
function! LLMAgent_ACPOpen()
    if s:acp_job_id is v:null
        return 0
    endif
    if has('nvim')
        return type(s:acp_job_id) == v:t_number && s:acp_job_id > 0
    endif
    return type(s:acp_job_id) == v:t_job && job_status(s:acp_job_id) ==# 'run'
endfunction

" Send one JSON-RPC request over the ACP connection WITHOUT blocking. The
" response is delivered asynchronously: when it arrives, the stdout handler
" (LLMAgent_HandleACPMessage) invokes s:acp_callback with the 'result' dict
" (or v:null on error/timeout). Vim stays responsive while the agent thinks.
" a:phase names the step we are waiting on ('initialize', 'session_new',
" 'prompt', 'oneshot') so the callback can route the result.
function! LLMAgent_ACPSendRequest(method, params, phase, Callback)
    let l:id = s:acp_next_req_id
    let s:acp_next_req_id += 1
    let s:acp_pending_reqs[l:id] = a:method
    let s:acp_phase = a:phase
    let s:acp_callback = a:Callback
    call LLMAgent_SendACP({
        \ 'jsonrpc': '2.0',
        \ 'method': a:method,
        \ 'params': a:params,
        \ 'id': l:id,
        \ })
endfunction

" Send a session/prompt turn asynchronously. The agent streams updates via
" session/update (handled by the stdout callbacks, which append to
" s:acp_response_text / s:acp_write_list) and finally answers the
" session/prompt request; a:Callback is invoked with the result when it does.
function! LLMAgent_ACPSendPrompt(content_blocks, Callback)
    let s:acp_response_text = ''
    let s:acp_turn_error = ''
    call LLMAgent_ACPSendRequest('session/prompt', {'sessionId': s:acp_session_id, 'prompt': a:content_blocks}, 'prompt', a:Callback)
endfunction

function! LLMAgent_EnsureACP()
    " Drop a stale handle so we start a fresh process when the agent died.
    if LLMAgent_ACPOpen()
        if has('nvim')
            try
                call jobpid(s:acp_job_id)
            catch
                let s:acp_job_id = v:null
            endtry
        else
            if job_status(s:acp_job_id) ==# 'fail'
                let s:acp_job_id = v:null
            endif
        endif
    endif

    if LLMAgent_ACPOpen()
        return 1
    endif

    let s:acp_job_id = LLMAgent_JobStart(g:llm_agent_acp_cmd, function('LLMAgent_ACPOnExit'), function('LLMAgent_ACPOnStdout'))
    if s:acp_job_id is v:null
        return 0
    endif

    let s:acp_session_id = ''
    let s:acp_pending_reqs = {}
    let s:acp_prompt_resolved = 0
    return 1
endfunction

function! LLMAgent_StopACP()
    call LLMAgent_JobStop(s:acp_job_id)
    call LLMAgent_ACPResetState()
endfunction

" Cancel an in-flight 'api' backend request (the async curl job) and reset the
" tool-loop state so a new turn can start. Safe to call when nothing is running.
" Mirrors LLMAgent_StopACP for the ACP backend.
function! LLMAgent_Stop()
    if s:llm_agent_api_cb isnot '' || LLMAgent_JobRunning(s:llm_agent_api_job)
        call LLMAgent_SidebarLog('Stopped', 'System')
    endif
    call LLMAgent_JobStop(s:llm_agent_api_job)
    call LLMAgent_APIClearJobState()
    call LLMAgent_StopSpinner()
    let s:llm_agent_turn = 0
    let s:llm_agent_single_ctx = {}
endfunction

" Reset ALL ACP transient state. Called on stop, before a new session, and on
" unclean exit. Keeps s:acp_next_req_id so request IDs don't collide.
function! LLMAgent_ACPResetState()
    let s:acp_job_id = v:null
    let s:acp_session_id = ''
    let s:acp_pending_reqs = {}
    let s:acp_prompt_resolved = 0
    let s:acp_initialized = 0
    let s:acp_agent_name = ''
    let s:acp_write_list = []
    let s:acp_response_text = ''
    let s:acp_turn_error = ''
    let s:acp_terminal_output = ''
    let s:acp_phase = ''
    let s:acp_callback = ''
    let s:acp_oneshot_ctx = {}
    let s:acp_prompt_text = ''
    let s:acp_mode = ''
    let s:acp_oneshot_cb = ''
    call LLMAgent_StopSpinner()
endfunction

function! LLMAgent_SendACP(msg)
    if !LLMAgent_ACPOpen()
        return
    endif
    let l:json_str = type(a:msg) == v:t_dict ? json_encode(a:msg) : a:msg
    if has('nvim')
        call chansend(s:acp_job_id, l:json_str . "\n")
    else
        call ch_sendraw(s:acp_job_id, l:json_str . "\n")
    endif
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - ACP Message Handler
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" Variadic so the same function serves both editors: Nvim calls the job's
" on_stdout as (job_id, data, event) — 3 list-args — while Vim's out_cb calls
" it as (channel, msg). a:2 is the payload either way. A fixed 3-arg
" signature throws E119 under Vim.
function! LLMAgent_ACPOnStdout(...)
    if has('nvim')
        let l:lines = a:2
    else
        " Vim: data is a single string, split by newline
        let l:lines = split(a:2, "\n", 1)
    endif
    for l:line in l:lines
        if empty(l:line)
            continue
        endif
        " Skip non-JSON startup output
        if l:line[0] != '{' && l:line[0] != '['
            continue
        endif
        call LLMAgent_HandleACPMessage(l:line)
    endfor
endfunction

function! LLMAgent_ACPOnExit(...)
    " Variadic exit callback: nvim's on_exit passes (job_id, exit_code, event);
    " Vim's exit_cb passes (job, status) — a:1/a:2 line up either way.
    "
    " Ignore a stale exit callback from a job we already stopped and replaced.
    " Only act when the callback is for the job we currently track — otherwise
    " a killed predecessor's late callback would clobber a freshly started
    " replacement (e.g. :LLMReset then an immediate :LLMAgent), leaving the new
    " job orphaned and init stuck.
    if s:acp_job_id is v:null
        return
    endif
    if has('nvim')
        if a:1 != s:acp_job_id
            return
        endif
    else
        if type(a:1) == v:t_job
            if type(s:acp_job_id) != v:t_job || a:1 isnot s:acp_job_id
                return
            endif
        else
            " a:1 is a channel (string command via shell produced channel-style
            " arg in some Vim builds): only treat as stale when a newer job
            " already replaced the one we track.
            if LLMAgent_ACPOpen() && type(s:acp_job_id) == v:t_job && a:1 isnot s:acp_job_id
                return
            endif
        endif
    endif
    call LLMAgent_ACPResetState()
    " If prompt was not yet resolved, mark with error
    if !s:acp_prompt_resolved
        let s:acp_turn_error = 'ACP process exited (code ' . a:2 . ')'
        let s:acp_prompt_resolved = 1
    endif
endfunction

function! LLMAgent_HandleACPMessage(line)
    try
        let l:msg = json_decode(a:line)
    catch
        return
    endtry

    " Check if it's a notification (no id field) - always a session/update
    if !has_key(l:msg, 'id')
        if has_key(l:msg, 'method') && l:msg['method'] == 'session/update'
            call LLMAgent_HandleACPUpdate(l:msg['params'])
        endif
        return
    endif

    " Check if it's a response to one of our requests
    if has_key(l:msg, 'result') || has_key(l:msg, 'error')
        let l:id = has_key(l:msg, 'id') ? l:msg['id'] : 0
        let l:req = get(s:acp_pending_reqs, l:id, '')
        if !empty(l:req)
            call remove(s:acp_pending_reqs, l:id)
            " Derive per-request state, then hand the result to the async
            " callback (s:acp_callback) so Vim never blocks on the agent.
            let l:phase = s:acp_phase
            let l:Cb = s:acp_callback
            let s:acp_phase = ''
            let s:acp_callback = ''
            if has_key(l:msg, 'error')
                call LLMAgent_ACPHandleError(l:id, l:req, l:msg['error'])
                if !empty(l:Cb)
                    call call(l:Cb, [v:null])
                endif
                return
            endif
            if l:req == 'initialize'
                let s:acp_initialized = 1
                let l:info = get(l:msg['result'], 'agentInfo', {})
                let s:acp_agent_name = get(l:info, 'name', '')
            elseif l:req == 'session/new'
                let s:acp_session_id = l:msg['result']['sessionId']
            endif
            if !empty(l:Cb)
                call call(l:Cb, [l:msg['result']])
            endif
            return
        endif
    endif

    " It's a request from the agent (has method + id, not a response)
    if has_key(l:msg, 'method') && has_key(l:msg, 'id')
        call LLMAgent_HandleACPRequest(l:msg)
        return
    endif
endfunction

function! LLMAgent_HandleACPRequest(msg)
    let l:method = a:msg['method']
    let l:id = a:msg['id']
    let l:params = get(a:msg, 'params', {})

    if l:method == 'fs/read_text_file'
        let l:path = l:params['path']
        let l:content = ''
        if filereadable(l:path)
            let l:lines = readfile(l:path)
            let l:content = join(l:lines, "\n")
        else
            call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'error': {'code': -32002, 'message': 'File not found: ' . l:path}})
            return
        endif
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {'content': l:content}})

    elseif l:method == 'fs/write_text_file'
        let l:path = l:params['path']
        let l:content = l:params['content']
        " Defer write: tell agent success, queue for user approval
        call add(s:acp_write_list, {'path': l:path, 'content': l:content})
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {}})

    elseif l:method == 'terminal/create'
        let l:command = l:params['command']
        let l:cwd = get(l:params, 'cwd', '.')
        let l:cmd = 'cd ' . shellescape(l:cwd) . ' 2>/dev/null && ' . l:command . ' 2>&1'
        let l:output = system(l:cmd)
        let l:terminal_id = reltime()
        let s:acp_terminal_output = l:output
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {'terminalId': string(l:terminal_id)}})

    elseif l:method == 'terminal/output'
        let l:terminal_id = l:params['terminalId']
        let l:output = get(s:, 'acp_terminal_output', '')
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {'output': l:output, 'exitStatus': {'exitCode': 0}, 'truncated': v:false}})

    elseif l:method == 'terminal/wait_for_exit'
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {'exitCode': 0}})

    elseif l:method == 'terminal/kill'
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {}})

    elseif l:method == 'terminal/release'
        let s:acp_terminal_output = ''
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {}})

    elseif l:method == 'session/request_permission'
        " Auto-allow all permissions from the agent
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'result': {'outcome': {'selected': {'optionId': 'allow_once'}}}})

    else
        call LLMAgent_SendACP({'jsonrpc': '2.0', 'id': l:id, 'error': {'code': -32601, 'message': 'Method not found: ' . l:method}})
    endif
endfunction

function! LLMAgent_ACPHandleError(id, method, error)
    let l:err_msg = LLMAgent_ToString(get(a:error, 'message', a:error))
    if a:method == 'session/prompt'
        let s:acp_turn_error = l:err_msg
        let s:acp_prompt_resolved = 1
    endif
    call LLMAgent_SidebarLog('ACP ' . a:method . ' error: ' . l:err_msg, 'Error')
endfunction

function! LLMAgent_HandleACPUpdate(params)
    let l:update = get(a:params, 'update', {})
    if empty(l:update)
        return
    endif

    " Handle agent_message_chunk streaming updates. The content field can be
    " either a single content block (dict, e.g. {"type":"text","text":"..."})
    " or a list of blocks depending on the ACP server version; handle both.
    if has_key(l:update, 'content')
        let l:content = l:update['content']
        let l:blocks = type(l:content) == type([]) ? l:content : [l:content]
        for l:block in l:blocks
            if type(l:block) == type({}) && get(l:block, 'type', '') ==# 'text'
                let s:acp_response_text .= l:block['text']
            endif
        endfor
    endif

    " Handle Diff notifications
    if has_key(l:update, 'diff') && type(l:update['diff']) == v:t_list
        for l:diff in l:update['diff']
            if has_key(l:diff, 'path') && has_key(l:diff, 'new')
                call add(s:acp_write_list, {'path': l:diff['path'], 'content': l:diff['new']})
            endif
        endfor
    endif

    " Handle ToolCallComplete - log tool activity
    if has_key(l:update, 'toolCallComplete')
        let l:tool = l:update['toolCallComplete']
        let l:name = get(l:tool, 'name', 'unknown')
        call LLMAgent_SidebarLog(l:name, 'Tool')
    endif
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - ACP Agent Loop
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" Perform the ACP initialize handshake asynchronously. The server requires
" an initialize request (and its response) followed by a
" notifications/initialized notification BEFORE any session/new. Without
" this, session/new gets no session. Idempotent: skips if already
" initialized. a:Callback is invoked with 1 on success, 0 on failure.
function! LLMAgent_ACPInitialize(Callback)
    if s:acp_initialized
        call call(a:Callback, [1])
        return
    endif
    call LLMAgent_ACPSendRequest('initialize', {'protocolVersion': 1, 'clientCapabilities': {}}, 'initialize', a:Callback)
endfunction

" Create an ACP session asynchronously. opencode requires mcpServers to be
" an array (omitting it makes session/new fail with "Invalid params"); cwd
" is the project root. a:Callback is invoked with 1 on success, 0 on failure.
function! LLMAgent_ACPSessionNew(Callback)
    if !empty(s:acp_session_id)
        call call(a:Callback, [1])
        return
    endif
    let l:cwd = getcwd()
    call LLMAgent_ACPSendRequest('session/new', {'cwd': l:cwd, 'mcpServers': []}, 'session_new', a:Callback)
endfunction

" Render the conversation history as labelled text, the way ACP turns must be
" sent (ACP has no message list — everything is one prompt string).
" Tool messages are skipped: their effects are already reflected in the files.
function! LLMAgent_ACPBuildPromptBlocks(prompt)
    let l:system_prompt = LLMAgent_GetAgentSystemPrompt()
    let l:body = ''
    if empty(s:llm_agent_messages)
        " New conversation: system prompt + user prompt.
        let l:body = empty(a:prompt) ? '' : a:prompt
    else
        " Continue existing conversation - send full message history as
        " formatted text. Tool messages are skipped: their effects were
        " already summarized in assistant turns.
        for l:msg in s:llm_agent_messages
            if l:msg['role'] == 'system'
                let l:body .= '[System]' . "\n" . l:msg['content'] . "\n\n"
            elseif l:msg['role'] == 'user'
                let l:body .= '[User]' . "\n" . l:msg['content'] . "\n\n"
            elseif l:msg['role'] == 'assistant'
                let l:body .= '[Assistant]' . "\n" . l:msg['content'] . "\n\n"
            endif
        endfor
        if !empty(a:prompt)
            let l:body .= '[User]' . "\n" . a:prompt
        endif
    endif
    let l:text = empty(l:body) ? l:system_prompt : l:system_prompt . "\n\n---\n\n" . l:body
    return [{'type': 'text', 'text': l:text}]
endfunction

function! LLMAgent_RunWithToolsACP(prompt)
    let s:acp_response_text = ''
    let s:acp_write_list = []
    let s:acp_turn_error = ''
    let s:acp_mode = 'chat'
    let s:acp_prompt_text = a:prompt

    " Start ACP process if not running
    if !LLMAgent_EnsureACP()
        call LLMAgent_SidebarLog('Failed to start ACP process', 'Error')
        return
    endif

    " Show an animated spinner over this thinking line while the agent works.
    call LLMAgent_BeginThinking()

    " Complete the initialize handshake before any session/new. Async: the
    " callback chains into session/new then the prompt turn, so Vim never
    " blocks while the agent thinks.
    call LLMAgent_ACPInitialize(function('LLMAgent_ACPOnInit'))
endfunction

" Async continuation: initialize handshake done. If it failed, stop; else
" create the session, then send the prompt turn. a:res is the initialize
" result dict, or v:null on error.
function! LLMAgent_ACPOnInit(res)
    if a:res is v:null
        call LLMAgent_SidebarLog('Failed to initialize ACP session', 'Error')
        return
    endif
    call LLMAgent_ACPSessionNew(function('LLMAgent_ACPOnSessionNew'))
endfunction

" Async continuation: session created. If it failed, stop; else send the
" prompt turn. a:res is the session/new result dict, or v:null on error.
function! LLMAgent_ACPOnSessionNew(res)
    if a:res is v:null
        call LLMAgent_SidebarLog('Failed to create ACP session', 'Error')
        return
    endif
    call LLMAgent_ACPSendPrompt(LLMAgent_ACPBuildPromptBlocks(s:acp_prompt_text), function('LLMAgent_ACPOnPrompt'))
endfunction

" Async continuation: prompt turn resolved. Stream the response, store the
" conversation history, run write approval, and reload changed buffers.
function! LLMAgent_ACPOnPrompt(res)
    call LLMAgent_StopSpinner()
    if a:res is v:null
        call LLMAgent_SidebarLog(empty(s:acp_turn_error) ? 'ACP process died during turn' : s:acp_turn_error, 'Error')
        return
    endif

    " Stream accumulated response to sidebar
    if !empty(s:acp_response_text)
        call LLMAgent_SidebarLog(s:acp_response_text, 'Agent')
    endif

    " Store in conversation history
    if empty(s:llm_agent_messages) && !empty(s:acp_prompt_text)
        let s:llm_agent_messages = [
            \ {'role': 'system', 'content': LLMAgent_GetAgentSystemPrompt()},
            \ {'role': 'user', 'content': s:acp_prompt_text}
            \ ]
    elseif !empty(s:acp_prompt_text)
        call add(s:llm_agent_messages, {'role': 'user', 'content': s:acp_prompt_text})
    endif
    if !empty(s:acp_response_text)
        call add(s:llm_agent_messages, {'role': 'assistant', 'content': s:acp_response_text})
    endif

    " Write approval — sync to shared write list for approval callbacks
    let s:llm_agent_write_list = s:acp_write_list
    call LLMAgent_FinishAgentTurn('')

    " The ACP agent (e.g. opencode) writes files directly to disk, bypassing
    " our write queue, so reload any open buffer whose file changed on disk.
    call LLMAgent_ReloadChangedBuffers()
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Display Window
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_DisplayOpen(text, source_buf, source_range, mode)
    " mode: 'view', 'write', 'replace'
    " source_range: for 'write' -> [line, col]; for 'replace' -> [line1, line2]

    if has('nvim')
        call LLMAgent_DisplayFloating(a:text, a:source_buf, a:source_range, a:mode)
    elseif has('popupwin')
        call LLMAgent_DisplayPopup(a:text, a:source_buf, a:source_range, a:mode)
    else
        call LLMAgent_DisplayPreview(a:text, a:source_buf, a:source_range, a:mode)
    endif
endfunction

function! LLMAgent_DisplaySetupBuffer(buf, source_buf, source_range, mode)
    call setbufvar(a:buf, '&buftype', 'nofile')
    call setbufvar(a:buf, '&bufhidden', 'wipe')
    call setbufvar(a:buf, '&swapfile', 0)
    " The LLM answers in Markdown (headings, lists, code fences). Render it
    " with the markdown syntax so the result is readable, not a raw blob.
    call setbufvar(a:buf, '&filetype', 'markdown')
    call setbufvar(a:buf, 'llm_agent_source_buf', a:source_buf)
    call setbufvar(a:buf, 'llm_agent_source_range', a:source_range)
    call setbufvar(a:buf, 'llm_agent_mode', a:mode)
endfunction

function! LLMAgent_DisplayFloating(text, source_buf, source_range, mode)
    let l:buf = nvim_create_buf(v:false, v:true)
    call nvim_buf_set_lines(l:buf, 0, -1, v:true, split(a:text, '\n'))
    call LLMAgent_DisplaySetupBuffer(l:buf, a:source_buf, a:source_range, a:mode)
    call nvim_buf_set_option(l:buf, 'modifiable', v:false)

    let l:lines = split(a:text, '\n')
    " 64% of the screen area: width and height each 64% of the terminal.
    let l:width = min([float2nr(&columns * 0.64), &columns - 8])
    let l:height = min([float2nr(&lines * 0.64), &lines - 6])
    if l:height < 3
        let l:height = 3
    endif

    let l:row = (&lines - l:height) / 2
    let l:col = (&columns - l:width) / 2

    let s:llm_agent_win = nvim_open_win(l:buf, v:true, {
        \ 'relative': 'editor',
        \ 'width': l:width,
        \ 'height': l:height,
        \ 'row': l:row,
        \ 'col': l:col,
        \ 'style': 'minimal',
        \ 'border': 'single',
        \ })

    " Buffer-local keymaps for the floating window
    call nvim_buf_set_keymap(l:buf, 'n', '<CR>', ':call LLMAgent_AcceptFloating()<CR>', {'silent': v:true, 'nowait': v:true})
    call nvim_buf_set_keymap(l:buf, 'n', 'q', ':call LLMAgent_CloseFloating()<CR>', {'silent': v:true, 'nowait': v:true})
    call nvim_buf_set_keymap(l:buf, 'n', '<Esc>', ':call LLMAgent_CloseFloating()<CR>', {'silent': v:true, 'nowait': v:true})
endfunction

function! LLMAgent_DisplayPopup(text, source_buf, source_range, mode)
    let l:lines = split(a:text, '\n')
    " 64% of the screen area: width and height each 64% of the terminal.
    let l:width = min([float2nr(&columns * 0.64), &columns - 8])
    let l:height = min([float2nr(&lines * 0.64), &lines - 6])
    if l:height < 3
        let l:height = 3
    endif

    " Store metadata for accept
    let s:llm_agent_popup_source_buf = a:source_buf
    let s:llm_agent_popup_source_range = a:source_range
    let s:llm_agent_popup_mode = a:mode
    let s:llm_agent_popup_text = a:text

    let s:llm_agent_popup_id = popup_create(l:lines, {
        \ line: (&lines - l:height) / 2,
        \ col: (&columns - l:width) / 2,
        \ minwidth: l:width,
        \ maxwidth: l:width,
        \ minheight: l:height,
        \ maxheight: l:height,
        \ padding: [1,1,1,1],
        \ border: [],
        \ title: ' LLM Agent (Enter=accept, q=close) ',
        \ close: 'button',
        \ mapping: 0,
        \ filter: function('LLMAgent_PopupFilter'),
        \ })
endfunction

function! LLMAgent_PopupFilter(id, key)
    if a:key == 'q' || a:key == "\<Esc>" || a:key == "\x1b"
        call popup_close(a:id)
        return 1
    elseif a:key == "\<CR>" || a:key == "\r" || a:key == "\n"
        call popup_close(a:id)
        call LLMAgent_AcceptFromPopup()
        return 1
    endif
    " Allow scrolling
    return 0
endfunction

function! LLMAgent_DisplayPreview(text, source_buf, source_range, mode)
    " Use preview window as legacy fallback
    execute 'pedit LLMAgent-Response'
    wincmd P
    setlocal modifiable
    %delete _
    call setline(1, split(a:text, '\n'))
    call LLMAgent_DisplaySetupBuffer(bufnr('%'), a:source_buf, a:source_range, a:mode)
    setlocal nomodifiable

    nnoremap <buffer> <silent> <CR> :call LLMAgent_AcceptFromPreview()<CR>
    nnoremap <buffer> <silent> q :pclose<CR>
    nnoremap <buffer> <silent> <Esc> :pclose<CR>

    wincmd p
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Accept Actions
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_AcceptFloating()
    if !has('nvim') || !exists('s:llm_agent_win')
        return
    endif
    let l:buf = nvim_win_get_buf(s:llm_agent_win)
    let l:text = join(nvim_buf_get_lines(l:buf, 0, -1, v:true), "\n")
    let l:source_buf = getbufvar(l:buf, 'llm_agent_source_buf')
    let l:source_range = getbufvar(l:buf, 'llm_agent_source_range')
    let l:mode = getbufvar(l:buf, 'llm_agent_mode')

    call nvim_win_close(s:llm_agent_win, v:true)
    unlet s:llm_agent_win

    call LLMAgent_DoAccept(l:text, l:source_buf, l:source_range, l:mode)
endfunction

function! LLMAgent_CloseFloating()
    if has('nvim') && exists('s:llm_agent_win')
        call nvim_win_close(s:llm_agent_win, v:true)
        unlet s:llm_agent_win
    endif
endfunction

function! LLMAgent_AcceptFromPopup()
    if !exists('s:llm_agent_popup_text')
        return
    endif
    let l:text = s:llm_agent_popup_text
    let l:source_buf = s:llm_agent_popup_source_buf
    let l:source_range = s:llm_agent_popup_source_range
    let l:mode = s:llm_agent_popup_mode

    call LLMAgent_DoAccept(l:text, l:source_buf, l:source_range, l:mode)
endfunction

function! LLMAgent_AcceptFromPreview()
    let l:buf = bufnr('%')
    let l:text = join(getline(1, '$'), "\n")
    let l:source_buf = getbufvar(l:buf, 'llm_agent_source_buf')
    let l:source_range = getbufvar(l:buf, 'llm_agent_source_range')
    let l:mode = getbufvar(l:buf, 'llm_agent_mode')

    pclose

    call LLMAgent_DoAccept(l:text, l:source_buf, l:source_range, l:mode)
endfunction

function! LLMAgent_DoAccept(text, source_buf, source_range, mode)
    let l:win_buf = bufnr('%')
    if l:win_buf != a:source_buf
        execute 'buffer ' . a:source_buf
    endif

    if a:mode == 'write'
        " a:source_range = [line, col] - cursor position
        call cursor(a:source_range[0], a:source_range[1])
        let l:lines = split(a:text, '\n')
        call append(line('.'), l:lines)
    elseif a:mode == 'replace'
        " a:source_range = [line1, line2] - selection range
        let l:lines = split(a:text, '\n')
        execute a:source_range[0] . ',' . a:source_range[1] . 'delete _'
        call append(a:source_range[0] - 1, l:lines)
        " Remove the extra empty line at the end
        if getline(a:source_range[0] + len(l:lines)) == ''
            execute (a:source_range[0] + len(l:lines)) . 'delete _'
        endif
    endif
    " 'view' mode does nothing
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Core Execute
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! LLMAgent_ToolReadFile(args)
    if !has_key(a:args, 'path')
        return {'ok': 0, 'error': 'read_file: missing "path" argument'}
    endif
    let l:path = LLMAgent_ResolveToolPath(a:args['path'])
    if empty(l:path)
        return {'ok': 0, 'error': 'read_file: empty "path"'}
    endif
    if LLMAgent_IsOutsideProject(l:path)
        return {'ok': 0, 'error': 'read_file: refused to read outside project (' . l:path . ')'}
    endif
    let l:pending = LLMAgent_PendingContent(l:path)
    if type(l:pending) != type('') && !filereadable(l:path)
        return {'ok': 0, 'error': 'read_file: file not found (' . l:path . '). Use find or ls to locate it first.'}
    endif
    let l:lines = LLMAgent_CurrentLines(l:path)
    if LLMAgent_LooksBinary(l:lines)
        return {'ok': 0, 'error': 'read_file: ' . l:path . ' looks like a binary file, so it cannot be sent to the model. Use grep or find to locate text, or run a shell command to inspect it.'}
    endif
    let l:total = len(l:lines)
    let l:start = get(a:args, 'start_line', 0)
    let l:end = get(a:args, 'end_line', 0)
    if l:start > 0
        if l:start > l:total
            return {'ok': 0, 'error': 'read_file: start_line ' . l:start . ' is past end of file (' . l:total . ' lines)'}
        endif
        if l:end <= 0 || l:end > l:total
            let l:end = l:total
        endif
        if l:end < l:start
            return {'ok': 0, 'error': 'read_file: end_line ' . l:end . ' is before start_line ' . l:start}
        endif
        let l:lines = l:lines[l:start - 1 : l:end - 1]
        let l:header = 'Lines ' . l:start . '-' . l:end . ' of ' . l:path . ' (' . len(l:lines) . ' of ' . l:total . ' total):'
    else
        let l:header = 'Full file: ' . l:path . ' (' . l:total . ' lines):'
    endif
    " Number every line so the LLM can refer to specific lines.
    let l:numbered = []
    let l:first = (l:start > 0) ? l:start : 1
    let l:n = l:first
    for l:line in l:lines
        call add(l:numbered, printf('%4d| %s', l:n, l:line))
        let l:n += 1
    endfor
    " Keep whole numbered lines under the cap and tell the model where the
    " cut fell (and the start_line to continue from), so it can jump straight
    " to the rest instead of guessing a range.
    let l:shown = []
    let l:size = len(l:header) + 1
    let l:cut_short = 0
    for l:row in l:numbered
        if l:size + len(l:row) + 1 > s:llm_agent_read_max_chars
            if empty(l:shown)
                " The first line alone exceeds the cap: cut it by characters
                " so one huge line cannot blow past the cap.
                let l:room = max([1, s:llm_agent_read_max_chars - l:size - 1])
                let l:cut = strcharpart(l:row, 0, l:room)
                call add(l:shown, l:cut)
                let l:size += len(l:cut) + 1
                let l:cut_short = 1
            endif
            break
        endif
        call add(l:shown, l:row)
        let l:size += len(l:row) + 1
    endfor
    let l:content = l:header . "\n" . join(l:shown, "\n")
    if l:cut_short || len(l:shown) < len(l:numbered)
        let l:last = l:first + len(l:shown) - 1
        let l:content .= "\n... (truncated at line " . l:last . ' of ' . l:total . '; call read_file with start_line=' . (l:last + 1) . ' to read the rest)'
    endif
    " Mark this file as read so write_file / patch can verify the LLM
    " actually read it before modifying.
    let s:llm_agent_read_files[l:path] = 1
    return {'ok': 1, 'content': l:content}
endfunction

function! LLMAgent_ToolWriteFile(args)
    if !has_key(a:args, 'path') || !has_key(a:args, 'content')
        return {'ok': 0, 'error': 'write_file requires both "path" and "content" arguments'}
    endif
    let l:path = LLMAgent_ResolveToolPath(a:args['path'])
    if empty(l:path)
        return {'ok': 0, 'error': 'write_file: missing or empty "path"'}
    endif
    if LLMAgent_IsOutsideProject(l:path) || l:path =~ '\.git\(/\|$\|-\)'
        return {'ok': 0, 'error': 'write_file: refused to write outside project (' . l:path . ')'}
    endif
    " Refuse to write a file the LLM has not read in this conversation.
    " The LLM often makes up content based on stale memory; reading forces
    " it to use the current file. Allow an explicit override via the
    " write_file_force key (rarely useful).
    if !get(a:args, 'write_file_force', 0) && !has_key(s:llm_agent_read_files, l:path)
        " New file (doesn't exist) is OK — there's nothing to read.
        if filereadable(l:path)
            return {'ok': 0, 'error': 'write_file: refused — you have not called read_file on ' . l:path . ' in this conversation. Call read_file first, then call write_file with the COMPLETE current content (plus your changes). To override this safety check, pass write_file_force: true.'}
        endif
    endif
    " Decode escape sequences ONLY if the content has no real newlines. When
    " the LLM sends content as a JSON string, json_decode already turns \n
    " into real newlines, so a:args['content'] has real newlines as line
    " separators. Any literal \n / \t remaining in the content is part of the
    " SOURCE CODE (e.g. printf "...\n...", regex, etc.) and must be preserved —
    " decoding it would split lines and corrupt the file (see the same guard in
    " LLMAgent_ToolPatch). We only fall back to DecodeEscapes when there are no
    " real newlines at all, which means the LLM sent literal \n as line
    " separators (rare).
    let l:content = a:args['content']
    if stridx(l:content, "\n") < 0
        let l:content = LLMAgent_DecodeEscapes(l:content)
    endif
    if empty(l:content)
        return {'ok': 0, 'error': 'write_file: empty content; if you mean to create an empty file, send "\n"'}
    endif
    " Refuse content that looks like a diff, not a full file. After a failed
    " patch the LLM sometimes pastes the diff into write_file's content,
    " which would write the diff text as the file's literal contents.
    " Matches either a "headered" diff (^--- ...\n+++) or a headerless one
    " (^@@ -<digit>...).
    if l:content =~# '\m^--- .*\n+++ ' || l:content =~# '\m^@@ -\d'
        return {'ok': 0, 'error': 'write_file: content looks like a diff (starts with ---/+++ or @@). write_file expects the COMPLETE new file, not a diff. Re-send the full file content. (If you actually want to apply a diff, use the patch tool.)'}
    endif
    " Refuse content that is suspiciously shorter than the existing file.
    " This catches the "LLM sent only the changed lines" case which would
    " otherwise destroy the rest of the file. Bypass via write_file_force.
    let l:pending = LLMAgent_PendingContent(l:path)
    if type(l:pending) == type('')
        let l:existing = split(l:pending, "\n")
    else
        let l:existing = filereadable(l:path) ? readfile(l:path) : []
    endif
    if !empty(l:existing) && !get(a:args, 'write_file_force', 0)
        let l:new_lines = len(split(l:content, "\n", 1))
        let l:old_lines = len(l:existing)
        if l:new_lines > 0 && l:new_lines * 3 < l:old_lines
            return {'ok': 0, 'error': 'write_file: new content has ' . l:new_lines . ' line(s) but the file has ' . l:old_lines . '. This looks like a partial write that would destroy the file. Either (a) re-send the COMPLETE file (all ' . l:old_lines . ' lines, with your changes), or (b) pass write_file_force: true if you really intend to shrink the file this much.'}
        endif
    endif
    let l:queue_err = LLMAgent_QueueWrite(l:path, l:content)
    if !empty(l:queue_err)
        return {'ok': 0, 'error': 'write_file: ' . l:queue_err}
    endif
    let l:msg = 'Queued for approval: ' . l:path . ' (' . len(l:content) . ' bytes, ' . len(split(l:content, "\n", 1)) . ' lines). Will NOT be written to disk until the user approves in the sidebar.'
    return {'ok': 1, 'content': l:msg}
endfunction

function! LLMAgent_ToolPatch(args)
    if !has_key(a:args, 'path') || !has_key(a:args, 'diff')
        return {'ok': 0, 'error': 'patch requires both "path" and "diff" arguments'}
    endif
    let l:path = LLMAgent_ResolveToolPath(a:args['path'])
    if empty(l:path)
        return {'ok': 0, 'error': 'patch: missing or empty "path"'}
    endif
    if LLMAgent_IsOutsideProject(l:path) || l:path =~ '\.git\(/\|$\|-\)'
        return {'ok': 0, 'error': 'patch: refused to write outside project (' . l:path . ')'}
    endif
    " Decode escape sequences ONLY if the diff has no real newlines. When
    " the LLM sends the diff as a JSON string, json_decode already turns
    " \n into real newlines, so a:args['diff'] has real newlines as line
    " separators. Any literal \n / \t remaining in the content is part of
    " the SOURCE CODE (e.g. printf "...\n...") and must be preserved —
    " decoding it would split diff lines and corrupt the patch.
    let l:diff = a:args['diff']
    if stridx(l:diff, "\n") < 0
        let l:diff = LLMAgent_DecodeEscapes(l:diff)
    endif
    if type(LLMAgent_PendingContent(l:path)) != type('') && !filereadable(l:path)
        return {'ok': 0, 'error': 'patch: file not found (' . l:path . '). If the file is new, use write_file instead.'}
    endif
    " Refuse to patch a file the LLM has not read this session: a guessed
    " diff cannot match the current line content.
    if !get(a:args, 'patch_force', 0) && !has_key(s:llm_agent_read_files, l:path)
        return {'ok': 0, 'error': 'patch: refused — you have not called read_file on ' . l:path . ' in this conversation. Call read_file first so you know the EXACT current line content, then either (a) build a precise patch or (b) switch to write_file with the full new content. To override this safety check, pass patch_force: true.'}
    endif
    " Retry-loop breaker: refuse only an identical re-submission of a diff
    " that already failed twice. A different diff is always allowed through
    " so a good attempt can clear the tracker.
    if get(s:llm_agent_patch_fails, l:path, 0) >= 2
                \ && get(s:llm_agent_patch_fail_diffs, l:path, '') ==# l:diff
        return {'ok': 0, 'error': 'patch: ' . l:path . ' has already failed exactly ' . get(s:llm_agent_patch_fails, l:path, 0) . ' times with this same diff. It will not be applied. STOP re-sending this diff; call read_file to get the EXACT current content, then call write_file with the COMPLETE new file in `content`.'}
    endif

    let l:lines = LLMAgent_NormalizeDiffLines(split(l:diff, "\n", 1))
    if empty(l:lines)
        call LLMAgent_RecordPatchFail(l:path, l:diff)
        return {'ok': 0, 'error': 'patch: empty diff. If you only need to rewrite the file, use write_file.'}
    endif
    let l:lines = LLMAgent_StripDiffProse(l:lines)
    let l:original = LLMAgent_CurrentLines(l:path)
    let l:parsed = LLMAgent_ParseDiffHunks(l:lines)
    if has_key(l:parsed, 'error')
        call LLMAgent_RecordPatchFail(l:path, l:diff)
        call LLMAgent_DebugDumpPatchDiff(l:path, l:lines, l:parsed['error'])
        return {'ok': 0, 'error': 'patch: ' . l:parsed['error']}
    endif
    let l:applied = LLMAgent_ApplyDiffNatively(l:original, l:parsed['hunks'])
    if has_key(l:applied, 'error')
        call LLMAgent_RecordPatchFail(l:path, l:diff)
        call LLMAgent_DebugDumpPatchDiff(l:path, l:lines, l:applied['error'])
        return {'ok': 0, 'error': 'patch: ' . l:applied['error'] . "\n\nDO NOT RETRY the same diff. Call read_file on " . l:path . ' to get the EXACT current content, then call write_file with the COMPLETE new file in `content`. (The raw failing diff was saved to /tmp/LLMAgent_LastPatchFail.diff — share it if you want help diagnosing.)'}
    endif
    let l:content = join(l:applied['lines'], "\n")
    let l:queue_err = LLMAgent_QueueWrite(l:path, l:content)
    if !empty(l:queue_err)
        call LLMAgent_RecordPatchFail(l:path, l:diff)
        return {'ok': 0, 'error': 'patch: applied but ' . l:queue_err}
    endif
    return {'ok': 1, 'content': 'Patch applied and queued for approval: ' . l:path . ' (' . len(l:content) . ' bytes).'}
endfunction

" Normalize a unified diff's line endings and stray BOMs, then drop the
" leading/trailing blank lines LLMs add around the block.
function! LLMAgent_NormalizeDiffLines(lines)
    let l:out = []
    for l:line in a:lines
        let l:line = substitute(l:line, '\r$', '', '')
        let l:line = substitute(l:line, '^' . "\uFEFF", '', '')
        call add(l:out, l:line)
    endfor
    while !empty(l:out) && l:out[0] =~ '^\s*$'
        call remove(l:out, 0)
    endwhile
    while !empty(l:out) && l:out[-1] =~ '^\s*$'
        call remove(l:out, -1)
    endwhile
    return l:out
endfunction

" True when a line opens a hunk. The header's line numbers are treated as a
" hint only, so a header with a prose prefix is still recognized.
function! LLMAgent_IsHunkHeader(line)
    if a:line =~# '^\s*@@'
        return 1
    endif
    return a:line =~# '^[^ +\-\\].*@@\s*[-+0-9]'
endfunction

" Parse a unified diff into hunks of {'old': List, 'new': List, 'hint': N}.
" Each hunk's old side is its context + removed lines, the new side its
" context + added lines. Counts in the @@ header are ignored and derived
" from the body: wrong counts are a common LLM mistake that patch(1)
" rejects, and the body is the ground truth. 'hint' is the header's old
" start line (0-based, -1 when absent), used only to disambiguate matches.
" Returns {'hunks': [...]} or {'error': '...'}.
function! LLMAgent_ParseDiffHunks(lines)
    let l:hunks = []
    let l:cur = v:null
    let l:i = 0
    while l:i < len(a:lines)
        let l:line = a:lines[l:i]
        if LLMAgent_IsHunkHeader(l:line)
            if l:cur isnot v:null
                call add(l:hunks, l:cur)
            endif
            let l:hint = -1
            let l:m = matchlist(l:line, '@@\s*-\(\d\+\)')
            if !empty(l:m)
                let l:hint = max([0, str2nr(l:m[1]) - 1])
            endif
            let l:cur = {'old': [], 'new': [], 'hint': l:hint}
        elseif l:cur is v:null
            " File headers, git extended headers, prose: skip to the first hunk.
        elseif l:line =~# '^\\'
            " "\ No newline at end of file": no content on either side.
        elseif empty(l:line) && (l:i + 1 >= len(a:lines) || a:lines[l:i + 1] =~# '^\(@@\|---\s\|+++\s\|diff --git\|index \)')
            " Blank separator before the next hunk or after the last one.
        elseif l:line =~# '^[ +\-]'
            if l:line =~# '^+'
                call add(l:cur['new'], strpart(l:line, 1))
            elseif l:line =~# '^-'
                call add(l:cur['old'], strpart(l:line, 1))
            else
                call add(l:cur['old'], strpart(l:line, 1))
                call add(l:cur['new'], strpart(l:line, 1))
            endif
        elseif empty(l:line)
            " A blank line inside a hunk: an empty context line whose leading
            " space the LLM dropped.
            call add(l:cur['old'], '')
            call add(l:cur['new'], '')
        else
            " Anything else is trailing prose or a code fence: the diff ends.
            break
        endif
        let l:i += 1
    endwhile
    if l:cur isnot v:null
        call add(l:hunks, l:cur)
    endif
    if empty(l:hunks)
        return {'error': 'diff has no @@ hunk header. A unified diff must contain at least one "@@ ... @@" line. If you only need to rewrite the file, use write_file.'}
    endif
    for l:hunk in l:hunks
        if empty(l:hunk['old']) && empty(l:hunk['new'])
            return {'error': 'a hunk has no lines, so the input is not valid unified diff syntax. If you only need to rewrite the file, use write_file.'}
        endif
    endfor
    return {'hunks': l:hunks}
endfunction

" Compare one diff-side line with one file line. 'exact' is byte equality;
" 'rtrail' ignores trailing whitespace (also absorbs CRLF differences);
" 'ws' collapses all whitespace runs.
function! LLMAgent_DiffLineEq(a, b, mode)
    if a:a ==# a:b
        return 1
    endif
    if a:mode ==# 'exact'
        return 0
    endif
    if a:mode ==# 'rtrail'
        return substitute(a:a, '\s\+$', '', '') ==# substitute(a:b, '\s\+$', '', '')
    endif
    return substitute(a:a, '\s\+', ' ', '') ==# substitute(a:b, '\s\+', ' ', '')
endfunction

" All start indices >= a:from where a:needle occurs in a:lines under a:mode.
function! LLMAgent_FindSpanStarts(lines, needle, from, mode)
    let l:starts = []
    let l:n = len(a:needle)
    let l:i = max([0, a:from])
    while l:i + l:n <= len(a:lines)
        let l:k = 0
        while l:k < l:n && LLMAgent_DiffLineEq(a:lines[l:i + l:k], a:needle[l:k], a:mode)
            let l:k += 1
        endwhile
        if l:k == l:n
            call add(l:starts, l:i)
        endif
        let l:i += 1
    endwhile
    return l:starts
endfunction

" Apply parsed hunks to the original file lines in-process. Each hunk's old
" side is located by content, not by its header line numbers, so stale
" numbers and wrong counts still apply. Matching is tried exact, then
" trailing-whitespace-insensitive, then whitespace-collapsed. Returns
" {'lines': [...]} or {'error': '...'}.
function! LLMAgent_ApplyDiffNatively(original, hunks)
    let l:placements = []
    let l:cursor = 0
    for l:h in range(len(a:hunks))
        let l:hunk = a:hunks[l:h]
        if empty(l:hunk['old'])
            if !empty(a:original)
                return {'error': 'hunk ' . (l:h + 1) . ' of ' . len(a:hunks) . ' has only added lines, so there is nothing to locate it against an existing file. Use write_file with the COMPLETE new file instead.'}
            endif
            call add(l:placements, {'start': 0, 'old': 0, 'new': l:hunk['new']})
            continue
        endif
        let l:loc = {}
        for l:mode in ['exact', 'rtrail', 'ws']
            let l:starts = LLMAgent_FindSpanStarts(a:original, l:hunk['old'], l:cursor, l:mode)
            if empty(l:starts)
                continue
            endif
            let l:start = l:starts[0]
            if len(l:starts) > 1
                if l:hunk['hint'] < 0
                    return {'error': 'hunk ' . (l:h + 1) . ' of ' . len(a:hunks) . ': the context matches ' . len(l:starts) . ' places in the file. Add surrounding context lines, or use write_file with the COMPLETE new file.'}
                endif
                " Prefer the occurrence closest to the header's line number.
                let l:best = l:starts[0]
                for l:s in l:starts
                    if abs(l:s - l:hunk['hint']) < abs(l:best - l:hunk['hint'])
                        let l:best = l:s
                    endif
                endfor
                let l:start = l:best
            endif
            let l:loc = {'start': l:start, 'old': len(l:hunk['old'])}
            break
        endfor
        if empty(l:loc)
            return {'error': 'could not locate hunk ' . (l:h + 1) . ' of ' . len(a:hunks) . ' in the file. First expected line: ' . strpart(l:hunk['old'][0], 0, 80) . '. The file may have changed since you read it, or the context lines differ in content. Call read_file again, then use write_file with the COMPLETE new file.'}
        endif
        call add(l:placements, {'start': l:loc['start'], 'old': l:loc['old'], 'new': l:hunk['new']})
        let l:cursor = l:loc['start'] + l:loc['old']
    endfor

    let l:out = []
    let l:pos = 0
    for l:p in l:placements
        if l:p['start'] < l:pos
            return {'error': 'the hunks overlap in the file. Use write_file with the COMPLETE new file.'}
        endif
        while l:pos < l:p['start']
            call add(l:out, a:original[l:pos])
            let l:pos += 1
        endwhile
        for l:line in l:p['new']
            call add(l:out, l:line)
        endfor
        let l:pos = l:p['start'] + l:p['old']
    endfor
    while l:pos < len(a:original)
        call add(l:out, a:original[l:pos])
        let l:pos += 1
    endwhile
    return {'lines': l:out}
endfunction

" Strip everything before the first diff-structure line and drop pure
" prose / markdown fences, returning a cleaner copy of the diff. Used as
" a recovery step before parsing.
function! LLMAgent_StripDiffProse(lines)
    let l:i = 0
    let l:start = -1
    while l:i < len(a:lines)
        if a:lines[l:i] =~# '^---\s' || a:lines[l:i] =~# '^+++\s'
            let l:start = l:i
            break
        endif
        if a:lines[l:i] =~# '^@@\s'
            let l:start = l:i
            break
        endif
        if a:lines[l:i] =~# '^diff \-\-git'
            let l:start = l:i
            break
        endif
        if a:lines[l:i] =~# '^index\s'
            let l:start = l:i
            break
        endif
        let l:i += 1
    endwhile
    if l:start <= 0
        return a:lines
    endif
    " Drop a leading "@@@ -a +b @@@" mis-fire: if the first kept line is
    " a combined-diff header AND there's no ---/+++ pair in the remainder,
    " the diff is really prose with a fake header — bail out and return
    " the original (recover failed).
    let l:tail = a:lines[l:start : ]
    let l:has_hdr = 0
    for l:line in l:tail
        if l:line =~# '^---\s' || l:line =~# '^diff \-\-git' || l:line =~# '^index\s'
            let l:has_hdr = 1
            break
        endif
    endfor
    if !l:has_hdr
        return a:lines
    endif
    return l:tail
endfunction

" Save the failing diff for diagnosis. /tmp/LLMAgent_LastPatchFail.diff is
" overwritten on every failure and is the most useful artifact when
" "patch fails every time" — it shows exactly what the LLM sent.
function! LLMAgent_DebugDumpPatchDiff(path, lines, patch_err)
    try
        call writefile([
            \ 'LLMAgent patch failure at ' . strftime('%Y-%m-%dT%H:%M:%S'),
            \ 'target path: ' . a:path,
            \ '',
            \ 'patch error:',
            \ a:patch_err,
            \ '',
            \ 'raw diff lines (' . len(a:lines) . '):',
            \ ] + a:lines,
            \ '/tmp/LLMAgent_LastPatchFail.diff')
    catch
    endtry
endfunction

function! LLMAgent_ToolLs(args)
    let l:raw = get(a:args, 'path', '')
    let l:path = empty(l:raw) ? getcwd() : LLMAgent_ResolveToolPath(l:raw)
    if empty(l:path)
        return {'ok': 0, 'error': 'ls: missing "path"'}
    endif
    if LLMAgent_IsOutsideProject(l:path)
        return {'ok': 0, 'error': 'ls: refused to access outside project (' . l:path . ')'}
    endif
    if !isdirectory(l:path)
        return {'ok': 0, 'error': 'ls: directory not found (' . l:path . ')'}
    endif
    let l:entries = readdir(l:path)
    let l:result = 'Contents of ' . l:path . ' (' . len(l:entries) . ' entries):'
    let l:rows = []
    for l:entry in l:entries
        let l:full = l:path . '/' . l:entry
        if isdirectory(l:full)
            call add(l:rows, l:entry . '/')
        else
            call add(l:rows, l:entry)
        endif
    endfor
    if empty(l:rows)
        return {'ok': 1, 'content': l:result . "\n(empty directory)"}
    endif
    return {'ok': 1, 'content': l:result . "\n" . join(l:rows, "\n")}
endfunction

function! LLMAgent_ToolFind(args)
    if !has_key(a:args, 'pattern')
        return {'ok': 0, 'error': 'find: missing "pattern" argument'}
    endif
    let l:pattern = a:args['pattern']
    let l:base = getcwd()
    " If the user is editing a file, search relative to its project so a
    " pattern like "**/*.py" hits the right tree.
    if exists('s:llm_agent_working_buf') && bufexists(s:llm_agent_working_buf)
        let l:cand = fnamemodify(bufname(s:llm_agent_working_buf), ':p:h')
        if !empty(l:cand) && isdirectory(l:cand)
            let l:base = l:cand
        endif
    endif
    let l:files = globpath(l:base, l:pattern, 0, 1)
    if empty(l:files)
        return {'ok': 1, 'content': 'No files in ' . l:base . ' match pattern: ' . l:pattern}
    endif
    if len(l:files) > 200
        let l:files = l:files[:199]
        let l:result = 'First 200 of ' . l:pattern . ' matches under ' . l:base . ":\n" . join(l:files, "\n")
    else
        let l:result = 'Matches for ' . l:pattern . ' under ' . l:base . " (" . len(l:files) . " files):\n" . join(l:files, "\n")
    endif
    return {'ok': 1, 'content': l:result}
endfunction

function! LLMAgent_ToolGrep(args)
    if !has_key(a:args, 'pattern')
        return {'ok': 0, 'error': 'grep: missing "pattern" argument'}
    endif
    let l:pattern = a:args['pattern']
    let l:raw_path = get(a:args, 'path', '')
    let l:glob_filter = get(a:args, 'glob', '*')
    let l:path = empty(l:raw_path) ? getcwd() : LLMAgent_ResolveToolPath(l:raw_path)
    if empty(l:path)
        return {'ok': 0, 'error': 'grep: missing "path"'}
    endif
    if LLMAgent_IsOutsideProject(l:path)
        return {'ok': 0, 'error': 'grep: refused to search outside project (' . l:path . ')'}
    endif
    " Vim regex: anchor unanchored patterns at the start so the LLM's
    " common case ("function foo") matches a substring instead of treating
    " every space as an alternation.
    if l:pattern !~ '[\^$\\\.\*\[\(]'
        let l:pattern = '\V' . l:pattern
    endif
    let l:files = globpath(l:path, '**/' . l:glob_filter, 0, 1)
    let l:results = []
    let l:match_count = 0
    let l:capped = 0
    let l:skipped_binary = 0
    for l:file in l:files
        if !filereadable(l:file) || isdirectory(l:file)
            continue
        endif
        try
            let l:lines = readfile(l:file)
        catch
            continue
        endtry
        " Binary files cannot be sent to the model (the JSON encoder rejects
        " invalid UTF-8); skip them instead of poisoning the conversation.
        if LLMAgent_LooksBinary(l:lines)
            let l:skipped_binary += 1
            continue
        endif
        let l:line_num = 0
        for l:line in l:lines
            let l:line_num += 1
            try
                if l:line =~ l:pattern
                    if l:match_count >= 100
                        let l:capped = 1
                        break
                    endif
                    call add(l:results, l:file . ':' . l:line_num . ': ' . l:line)
                    let l:match_count += 1
                endif
            catch
                " Invalid Vim regex for this file's content; skip just this
                " file so other files still get searched.
                break
            endtry
        endfor
        if l:capped
            break
        endif
    endfor
    if l:capped
        call add(l:results, '... (truncated at 100 matches; narrow the pattern or glob to see more)')
    endif
    if l:skipped_binary > 0
        call add(l:results, '... (skipped ' . l:skipped_binary . ' binary file(s))')
    endif
    if empty(l:results)
        return {'ok': 1, 'content': 'No matches for /' . l:pattern . '/ under ' . l:path . ' (glob ' . l:glob_filter . ')'}
    endif
    return {'ok': 1, 'content': 'Matches for /' . l:pattern . '/ under ' . l:path . ' (glob ' . l:glob_filter . '):' . "\n" . join(l:results, "\n")}
endfunction

function! LLMAgent_ToolListBuffers(args)
    let l:bufs = []
    for l:i in range(1, bufnr('$'))
        if !buflisted(l:i)
            continue
        endif
        let l:name = bufname(l:i)
        if empty(l:name)
            let l:name = '[No Name]'
        endif
        call add(l:bufs, l:i . ': ' . l:name)
    endfor
    if empty(l:bufs)
        return {'ok': 1, 'content': 'No listed buffers.'}
    endif
    return {'ok': 1, 'content': 'Open buffers (' . len(l:bufs) . "):\n" . join(l:bufs, "\n")}
endfunction

" Dispatch table: the single source of truth mapping each tool name to the
" handler that executes it. Names are strings so the table can sit after the
" handlers regardless of load order. The JSON schemas live in
" LLMAgent_GetToolDefinitions; keep the two lists in step.
let s:llm_agent_tool_handlers = {
    \ 'read_file':    'LLMAgent_ToolReadFile',
    \ 'write_file':   'LLMAgent_ToolWriteFile',
    \ 'patch':        'LLMAgent_ToolPatch',
    \ 'ls':           'LLMAgent_ToolLs',
    \ 'find':         'LLMAgent_ToolFind',
    \ 'grep':         'LLMAgent_ToolGrep',
    \ 'list_buffers': 'LLMAgent_ToolListBuffers',
    \ }

function! LLMAgent_ExecuteTool(name, args)
    if !has_key(s:llm_agent_tool_handlers, a:name)
        return {'ok': 0, 'error': 'Unknown tool name: "' . a:name . '". Available: ' . join(sort(keys(s:llm_agent_tool_handlers)), ', ') . '.'}
    endif
    return call(s:llm_agent_tool_handlers[a:name], [a:args])
endfunction

" Decode one tool call's arguments. OpenAI sends 'arguments' as a JSON
" string, but some servers send a pre-parsed object. Returns
" {'args': <dict>} on success or {'error': '...'} — a malformed arguments
" string must NOT crash the turn with an uncaught E474.
function! LLMAgent_ParseToolArgs(raw_args)
    if type(a:raw_args) == type({})
        return {'args': a:raw_args}
    endif
    if type(a:raw_args) == type('')
        try
            let l:decoded = json_decode(a:raw_args)
            if type(l:decoded) != type({})
                let l:decoded = {'_raw': l:decoded}
            endif
            return {'args': l:decoded}
        catch
            return {'error': 'malformed tool arguments'}
        endtry
    endif
    return {'error': 'unexpected tool arguments type'}
endfunction

" Short one-line summary of tool arguments for the sidebar log.
function! LLMAgent_ToolArgsSummary(args)
    if has_key(a:args, 'path')
        return a:args['path']
    endif
    if has_key(a:args, 'pattern')
        return a:args['pattern']
    endif
    return ''
endfunction

" The assistant message that must be appended to the conversation history
" from one OpenAI chat-completion response (or {} when the response carries
" no choices at all). Keeping the raw message preserves tool_calls ids, the
" content, and any provider-specific extras the next request round-trips.
function! LLMAgent_ResponseMessage(data)
    if !has_key(a:data, 'choices') || empty(a:data['choices'])
        return {}
    endif
    return a:data['choices'][0]['message']
endfunction

" True when an OpenAI response message carries a non-empty content string.
function! LLMAgent_MessageHasText(message)
    let l:content = get(a:message, 'content', '')
    return type(l:content) == type('') ? !empty(trim(l:content)) : !empty(l:content)
endfunction

" Normalize a tool result into a flat string for sending back to the LLM.
" On success: returns the content. On failure: prefixes the error with a
" clear tag and a hint so the LLM can self-correct.
function! LLMAgent_FormatToolResult(tool_name, result)
    " Everything returned here is appended to the conversation and later
    " JSON-encoded, so strip bytes the encoder cannot represent.
    if !has_key(a:result, 'ok')
        " Backwards compat: old tools returned {content, error} only.
        if has_key(a:result, 'error')
            return '[TOOL_ERROR: ' . a:tool_name . '] ' . LLMAgent_SanitizeText(LLMAgent_ToString(a:result['error']))
        endif
        return LLMAgent_SanitizeText(get(a:result, 'content', ''))
    endif
    if a:result['ok']
        return LLMAgent_SanitizeText(get(a:result, 'content', ''))
    endif
    let l:err = get(a:result, 'error', 'unknown error')
    return '[TOOL_ERROR: ' . a:tool_name . '] ' . LLMAgent_SanitizeText(LLMAgent_ToString(l:err))
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private Functions - Sidebar
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" One-line status string naming the active backend and the model it uses.
" Shown at the top of the chat buffer so it's clear which engine is driving
" the tool. For 'api' the model is g:llm_agent_model; for 'acp' the model is
" whatever the ACP agent (e.g. claude-agent-acp) provides, so label it by the
" agent rather than a user-set model name.
function! LLMAgent_StatusLine()
    if g:llm_agent_backend ==# 'acp'
        " Use the agent name the ACP server reported at initialize
        " (e.g. "OpenCode", "Claude Code"); fall back to the command.
        let l:model = empty(s:acp_agent_name) ? g:llm_agent_acp_cmd : s:acp_agent_name
    else
        let l:model = g:llm_agent_model
    endif
    return 'mode: ' . g:llm_agent_backend . '  |  model: ' . l:model
endfunction

" Set a title bar on the current window. Neovim has a real top winbar; Vim
" (9.2) does not, so fall back to a bottom statusline there. a:title is the
" label; a:sub is an optional right-aligned detail (e.g. the model). The bar
" is highlighted with LLMAgentHiTitle.
" NOTE: we only touch the WINDOW-LOCAL statusline, never the global
" 'laststatus' (which in nvim is a global option — setting it would disable
" the statusline for every window, not just the sidebar).
function! LLMAgent_SetWindowTitle(title, sub)
    let l:bar = a:title
    if !empty(a:sub)
        let l:bar .= ' %=' . a:sub
    endif
    if has('nvim')
        setlocal winbar=%{%LLMAgent_WinBar()%}
        setlocal winhighlight=WinBar:LLMAgentHiTitle
        " Store the title per-window (w:), not in a shared s: var, so each
        " panel's winbar renders its own label.
        let w:llm_agent_winbar_title = a:title
        let w:llm_agent_winbar_sub = a:sub
        " nvim forces a statusline when more than one window is open, and an
        " EMPTY statusline falls back to the default buffer-info bar. Set it
        " to a single space so it renders as a blank bar — the winbar is the
        " only bar these panels need. This is window-local, so other windows
        " keep their normal statusline.
        let &l:statusline = ' '
    else
        " Vim statusline: escape % so it renders literally, then assign via
        " let (not execute) so spaces in the label are not split. Prefix the
        " highlight group with %#...# so the whole bar uses LLMAgentHiTitle.
        let l:bar = substitute(l:bar, '%', '%%', 'g')
        let &l:statusline = '%#LLMAgentHiTitle#' . l:bar
    endif
endfunction

" Neovim winbar callback: renders the title + right-aligned sub. Reads the
" window-local vars set by LLMAgent_SetWindowTitle, so each panel shows its
" own label.
function! LLMAgent_WinBar()
    let l:bar = get(w:, 'llm_agent_winbar_title', '')
    let l:sub = get(w:, 'llm_agent_winbar_sub', '')
    if !empty(l:sub)
        let l:bar .= ' %=' . l:sub
    endif
    return l:bar
endfunction

" Refresh the chat panel's title bar to reflect the current agent. Called on
" :LLMAgentSet so the winbar updates without reopening the sidebar.
function! LLMAgent_RefreshTitle()
    let l:chat_win = bufwinnr(bufnr('LLMAgent-Chat'))
    if l:chat_win > 0
        let l:cur = winnr()
        execute l:chat_win . 'wincmd w'
        call LLMAgent_SetWindowTitle('LLM Chat [' . s:llm_agent_current . ']', '')
        execute l:cur . 'wincmd w'
    endif
endfunction

function! LLMAgent_SidebarOpen()
    let l:sidebar_width = LLMAgent_GetSidebarWidth()
    let l:input_height = LLMAgent_GetInputHeight()

    " Check if sidebar already exists (chat buffer)
    let l:chat_buf = bufnr('LLMAgent-Chat')
    if l:chat_buf > 0
        let l:chat_win = bufwinnr(l:chat_buf)
        if l:chat_win > 0
            " Sidebar exists — resize to match current terminal
            call LLMAgent_ResizeSidebarWindows(l:sidebar_width, l:input_height)
            let l:input_buf = bufnr('LLMAgent-Input')
            let l:input_win = bufwinnr(l:input_buf)
            if l:input_win > 0
                execute l:input_win . 'wincmd w'
                return
            endif
            execute l:chat_win . 'wincmd w'
            return
        endif
    endif

    " Create sidebar: vertical split at dynamic width
    if g:llm_agent_sidebar == 'left'
        execute 'leftabove ' . l:sidebar_width . 'vnew'
    elseif g:llm_agent_sidebar == 'bottom'
        execute 'below ' . l:sidebar_width . 'new'
    else
        execute 'rightbelow ' . l:sidebar_width . 'vnew'
    endif

    " Top area: Chat buffer
    silent file LLMAgent-Chat
    setlocal buftype=nofile
    setlocal bufhidden=wipe
    setlocal noswapfile
    setlocal nonumber
    setlocal norelativenumber
    setlocal signcolumn=no
    setlocal wrap
    setlocal linebreak
    setlocal breakindent
    setlocal breakindentopt=shift:2
    setlocal showbreak=
    setlocal filetype=markdown
    call LLMAgent_SetWindowTitle('LLM Chat [' . s:llm_agent_current . ']', '')
    if line('$') == 1 && getline(1) == ''
        call setline(1, LLMAgent_StatusLine())
        call append(1, '')
    endif
    setlocal nomodifiable
    " Tab jumps to the other sidebar panel (input).
    nnoremap <buffer> <silent> <Tab> :call LLMAgent_SidebarNextPanel()<CR>
    inoremap <buffer> <silent> <Tab> <Esc>:call LLMAgent_SidebarNextPanel()<CR>
    " Shift+Tab cycles the agent persona.
    nnoremap <buffer> <silent> <S-Tab> :call LLMAgent_CycleAgent()<CR>
    inoremap <buffer> <silent> <S-Tab> <Esc>:call LLMAgent_CycleAgent()<CR>

    " Bottom area: Input buffer
    below new
    execute 'resize ' . l:input_height
    silent file LLMAgent-Input
    setlocal buftype=nofile
    setlocal bufhidden=wipe
    setlocal noswapfile
    setlocal nonumber
    setlocal norelativenumber
    setlocal signcolumn=no
    setlocal wrap
    setlocal linebreak
    setlocal breakindent
    setlocal modifiable
    call LLMAgent_SetWindowTitle('Message', '')
    nnoremap <buffer> <silent> <CR> :call LLMAgent_SendInput()<CR>
    " Tab jumps to the other sidebar panel (chat).
    nnoremap <buffer> <silent> <Tab> :call LLMAgent_SidebarNextPanel()<CR>
    inoremap <buffer> <silent> <Tab> <Esc>:call LLMAgent_SidebarNextPanel()<CR>
    " Shift+Tab cycles the agent persona.
    nnoremap <buffer> <silent> <S-Tab> :call LLMAgent_CycleAgent()<CR>
    inoremap <buffer> <silent> <S-Tab> <Esc>:call LLMAgent_CycleAgent()<CR>

    " Focus goes to input buffer
    let l:input_buf = bufnr('LLMAgent-Input')
    if l:input_buf > 0
        let l:input_win = bufwinnr(l:input_buf)
        if l:input_win > 0
            execute l:input_win . 'wincmd w'
        endif
    endif
endfunction

function! LLMAgent_ResizeSidebarWindows(sidebar_width, input_height)
    let l:chat_buf = bufnr('LLMAgent-Chat')
    let l:chat_win = bufwinnr(l:chat_buf)
    if l:chat_win > 0
        execute l:chat_win . 'wincmd w'
        execute 'vertical resize ' . a:sidebar_width
    endif
    let l:input_buf = bufnr('LLMAgent-Input')
    let l:input_win = bufwinnr(l:input_buf)
    if l:input_win > 0
        execute l:input_win . 'wincmd w'
        execute 'resize ' . a:input_height
    endif
endfunction

function! LLMAgent_OnResize()
    if bufnr('LLMAgent-Chat') > 0 && bufwinnr(bufnr('LLMAgent-Chat')) > 0
        call LLMAgent_ResizeSidebarWindows(LLMAgent_GetSidebarWidth(), LLMAgent_GetInputHeight())
    endif
endfunction

" Jump to the other sidebar panel (chat <-> input). Only acts when the current
" window is one of the two sidebar panels, so Tab elsewhere is unaffected.
function! LLMAgent_SidebarNextPanel()
    let l:cur = bufnr('%')
    let l:chat_buf = bufnr('LLMAgent-Chat')
    let l:input_buf = bufnr('LLMAgent-Input')
    if l:cur == l:chat_buf
        let l:target = l:input_buf
    elseif l:cur == l:input_buf
        let l:target = l:chat_buf
    else
        return
    endif
    let l:win = bufwinnr(l:target)
    if l:win > 0
        execute l:win . 'wincmd w'
    endif
endfunction

" Color table for sidebar log prefixes. Colors are defined at script
" load (see the `hi default LLMAgentHi*` lines near the top) and are the
" same regardless of colorscheme.
"   You / Agent / Error / Warning each get their own color.
"   Anything else (Tool, Result, System) is gray.
function! LLMAgent_PrefixHiGroup(prefix)
    if a:prefix ==# 'You'
        return 'LLMAgentHiYou'
    elseif a:prefix ==# 'Agent'
        return 'LLMAgentHiAgent'
    elseif a:prefix ==# 'Error'
        return 'LLMAgentHiError'
    elseif a:prefix ==# 'Warning'
        return 'LLMAgentHiWarning'
    endif
    return 'LLMAgentHiOther'
endfunction

" Log a "thinking..." line in the chat and start the animated spinner over it.
" Shared by every async turn start (chat, one-shot, ACP) so the busy indicator
" is always shown the same way. a:msg defaults to 'thinking...'; the chat tool
" loop passes a round counter.
function! LLMAgent_BeginThinking(...)
    let l:msg = get(a:, 1, 'thinking...')
    call LLMAgent_SidebarLog(l:msg, 'Agent')
    call LLMAgent_StartSpinner()
endfunction

" Start the "thinking" spinner over the current line of the chat buffer. The
" most recently appended line (s:llm_spinner_ln) is turned into a live
" animated frame that updates on a timer, so the user can see the agent is
" working. Because a job is pumping the async turn, timers fire normally and
" the editor never blocks.
function! LLMAgent_StartSpinner()
    if s:llm_spinner_timer > 0
        try | call timer_stop(s:llm_spinner_timer) | catch | endtry
        let s:llm_spinner_timer = 0
    endif
    let l:buf = bufnr('LLMAgent-Chat')
    if l:buf < 0
        " No chat buffer, so there is nothing to animate; leave the static msg.
        return
    endif
    " Target the last non-blank line (e.g. the 'thinking...' message just
    " logged). SidebarLog('...', 'Agent') adds a trailing blank line, so skip
    " any blank lines to reach the real message line. Use the buffer's own
    " line count (not the current window's) so the spinner works even when the
    " chat window is not the active one.
    let l:nl = len(getbufline(l:buf, 1, '$'))
    while l:nl > 1 && getbufline(l:buf, l:nl)[0] ==# ''
        let l:nl -= 1
    endwhile
    if l:nl <= 0
        return
    endif
    let s:llm_spinner_active = 1
    let s:llm_spinner_frame = 0
    let s:llm_spinner_buf = l:buf
    let s:llm_spinner_ln = l:nl
    " Keep the message text and strip any frame we appended on this line across
    " redraws. The frame is drawn AFTER the message (not before) so the leading
    " '[Agent]' tag stays at column 1 and keeps its highlight intact.
    let s:llm_spinner_msg = substitute(getbufline(l:buf, l:nl)[0], '\C\s*[⣾⣽⣻⢿⡿⣟⣯⣷]$', '', '')
    call LLMAgent_SpinnerTick()
    " 200ms = 5 frames/s, a comfortable pace for a spinner.
    let s:llm_spinner_timer = timer_start(200, function('LLMAgent_SpinnerTick'), {'repeat': -1})
endfunction

" Called each timer tick (and once from StartSpinner): draw the next frame
" over the animated line. Re-animates the same single line in place with
" setbufline, so the rest of the chat is untouched. Wipes to a final frame
" marker (spinner + 'done') — a clear visual end the user can scan for.
function! LLMAgent_SpinnerTick(...)
    if !s:llm_spinner_active
        return
    endif
    if s:llm_spinner_buf < 0 || !bufexists(s:llm_spinner_buf)
        " Chat buffer was wiped; nothing left to animate.
        call LLMAgent_StopSpinner()
        return
    endif
    let l:frame = s:llm_spinner_frames[s:llm_spinner_frame % len(s:llm_spinner_frames)]
    let s:llm_spinner_frame += 1
    " The target is the last line; a later :LLMAsk that logged over the line we
    " pinned is not ours to animate, so stop before clobbering it.
    if s:llm_spinner_ln > len(getbufline(s:llm_spinner_buf, 1, '$')) || s:llm_spinner_ln <= 0
        call LLMAgent_StopSpinner()
        return
    endif
    try
        call setbufvar(s:llm_spinner_buf, '&modifiable', 1)
        call setbufline(s:llm_spinner_buf, s:llm_spinner_ln, s:llm_spinner_msg . ' ' . l:frame)
        call setbufvar(s:llm_spinner_buf, '&modifiable', 0)
    catch
        call LLMAgent_StopSpinner()
        return
    endtry
    " Only redraw if the chat is actually on screen.
    let l:win = bufwinnr(s:llm_spinner_buf)
    if l:win > 0
        redraw
    endif
endfunction

" Freeze the animated line into its final state (spinner + 'done') and stop
" the timer. Called when the turn resolves or is cancelled. Idempotent.
function! LLMAgent_StopSpinner()
    if s:llm_spinner_timer > 0
        try | call timer_stop(s:llm_spinner_timer) | catch | endtry
        let s:llm_spinner_timer = 0
    endif
    if s:llm_spinner_active
        let s:llm_spinner_active = 0
        if s:llm_spinner_buf >= 0 && bufexists(s:llm_spinner_buf) && s:llm_spinner_ln > 0 && s:llm_spinner_ln <= len(getbufline(s:llm_spinner_buf, 1, '$'))
            try
                call setbufvar(s:llm_spinner_buf, '&modifiable', 1)
                call setbufline(s:llm_spinner_buf, s:llm_spinner_ln, s:llm_spinner_msg . ' done')
                call setbufvar(s:llm_spinner_buf, '&modifiable', 0)
            catch
            endtry
        endif
    endif
    let s:llm_spinner_buf = -1
    let s:llm_spinner_ln = 0
    let s:llm_spinner_msg = ''
endfunction

function! LLMAgent_SidebarLog(text, ...)
    let l:buf = bufnr('LLMAgent-Chat')
    if l:buf < 0
        return
    endif
    let l:win = bufwinnr(l:buf)
    if l:win < 0
        " Sidebar not visible, show it
        call LLMAgent_SidebarOpen()
    endif

    " Switch to chat buffer
    let l:cur_win = winnr()
    let l:chat_win = bufwinnr(bufnr('LLMAgent-Chat'))
    if l:chat_win != winnr()
        execute l:chat_win . 'wincmd w'
    endif

    setlocal modifiable
    let l:prefix = get(a:, 1, '')
    let l:text = substitute(LLMAgent_ToString(a:text), '\r\n\|\r', "\n", 'g')

    " Split on newlines and append each line individually
    " (Vim's append() does NOT split embedded \n into separate buffer lines)
    let l:lines = split(l:text, "\n", 1)
    if empty(l:lines)
        let l:lines = ['']
    endif

    if !empty(l:prefix)
        call append('$', '[' . l:prefix . '] ' . l:lines[0])
        " Highlight the [Prefix] tag in the line we just added.
        let l:hi = LLMAgent_PrefixHiGroup(l:prefix)
        if !empty(l:hi)
            let l:ln = line('$')
            " priority 10 = same as default, but scoped to the chat
            " window so it disappears when the buffer is wiped.
            call matchaddpos(l:hi, [[ln, 1, len(l:prefix) + 2]], 10, -1, {'window': l:chat_win})
        endif
        let l:i = 1
        while l:i < len(l:lines)
            call append('$', l:lines[l:i])
            let l:i += 1
        endwhile
        if l:prefix == 'Agent' || l:prefix == 'You'
            call append('$', '')
        endif
    else
        for l:line in l:lines
            call append('$', l:line)
        endfor
    endif
    normal! G
    setlocal nomodifiable

    execute l:cur_win . 'wincmd w'
    redraw
endfunction

function! LLMAgent_SendInput()
    " Grab all text from the input buffer
    let l:input_buf = bufnr('LLMAgent-Input')
    if l:input_buf < 0
        return
    endif
    let l:text = join(getbufline(l:input_buf, 1, '$'), "\n")
    let l:text = substitute(l:text, '\n\+$', '', '')
    if empty(l:text)
        return
    endif

    " Slash commands: if the input starts with '/', treat it as a control
    " command (agent switch, clear, help, ...) instead of sending it to the
    " LLM. The input buffer is cleared either way.
    if l:text[0] ==# '/'
        call LLMAgent_HandleSlashCommand(l:text)
        call LLMAgent_ClearInputBuffer(l:input_buf)
        return
    endif

    " Update working buffer: find the non-sidebar window
    let l:chat_buf = bufnr('LLMAgent-Chat')
    for l:w in range(1, winnr('$'))
        let l:b = winbufnr(l:w)
        if l:b != l:chat_buf && l:b != l:input_buf && buflisted(l:b)
            let l:bname = bufname(l:b)
            if !empty(l:bname) && l:bname !~ '^LLMAgent-'
                let s:llm_agent_working_buf = l:b
                break
            endif
        endif
    endfor

    " Log user message to chat
    call LLMAgent_SidebarLog(l:text, 'You')

    " Clear input buffer
    call LLMAgent_ClearInputBuffer(l:input_buf)

    " Continue the conversation
    call LLMAgent_ContinueChat(l:text)
endfunction

" Clear the Message input buffer (used after sending a message or running a
" slash command).
function! LLMAgent_ClearInputBuffer(input_buf)
    let l:cur_win = winnr()
    let l:input_win = bufwinnr(a:input_buf)
    if l:input_win <= 0
        return
    endif
    execute l:input_win . 'wincmd w'
    setlocal modifiable
    %delete _
    execute l:cur_win . 'wincmd w'
endfunction

" Dispatch a slash command typed in the Message input. a:cmd is the full input
" text starting with '/'. Unknown commands show the help list.
function! LLMAgent_HandleSlashCommand(cmd)
    let l:parts = split(a:cmd, '\s\+')
    let l:name = tolower(substitute(get(l:parts, 0, ''), '^/', '', ''))
    let l:arg = join(l:parts[1:], ' ')
    if l:name ==# 'agent'
        call LLMAgent_SetAgent(l:arg)
    elseif l:name ==# 'backend'
        call LLMAgent_SetBackend(l:arg)
    elseif l:name ==# 'model'
        call LLMAgent_SetModel(l:arg)
    elseif l:name ==# 'clear'
        call LLMAgent_ClearChat()
    elseif l:name ==# 'reset'
        call LLMAgent_Reset()
        call LLMAgent_SidebarLog('Session reset (history cleared)', 'System')
    elseif l:name ==# 'stop'
        call LLMAgent_Stop()
    elseif l:name ==# 'debug'
        call LLMAgent_DebugCmd(l:arg)
    elseif l:name ==# 'help' || empty(l:name)
        call LLMAgent_SlashHelp()
    else
        call LLMAgent_SidebarLog('Unknown command: /' . l:name, 'Error')
        call LLMAgent_SlashHelp()
    endif
endfunction

" Print the available slash commands into the chat as one compact block.
function! LLMAgent_SlashHelp()
    let l:help = "Slash commands:\n"
        \ . "  /agent [name]  switch agent (assistant|debugger|reviewer)\n"
        \ . "  /backend [api|acp] switch backend\n"
        \ . "  /model [name]  switch model\n"
        \ . "  /clear         clear the chat display\n"
        \ . "  /reset         reset conversation history\n"
        \ . "  /stop          cancel the in-flight turn\n"
        \ . "  /debug [on|off] toggle debug logging\n"
        \ . "  /help          show this list"
    call LLMAgent_SidebarLog(l:help, 'System')
endfunction

" Show a unified diff (current on-disk content vs proposed content) for each
" queued write, so the user can see exactly what will change before approving.
" Renders into the chat buffer with per-line highlighting: green for added
" lines, red for removed lines, purple for @@ hunk markers, gray for the
" file header. No-op if the file doesn't exist yet (new file).
function! LLMAgent_ShowApprovalDiff(write_list)
    for l:entry in a:write_list
        let l:path = l:entry['path']
        if !filereadable(l:path)
            call LLMAgent_SidebarLog('NEW FILE: ' . l:path, 'System')
            continue
        endif
        let l:old = tempname()
        let l:new = tempname()
        call writefile(readfile(l:path), l:old)
        call writefile(split(l:entry['content'], "\n", 1), l:new)
        let l:diff = system('diff -u --label a/' . shellescape(fnamemodify(l:path, ':t')) . ' --label b/' . shellescape(fnamemodify(l:path, ':t')) . ' ' . shellescape(l:old) . ' ' . shellescape(l:new) . ' 2>&1')
        call delete(l:old)
        call delete(l:new)
        if empty(l:diff)
            continue
        endif
        call LLMAgent_SidebarLog('Diff for ' . l:path . ':', 'System')
        call LLMAgent_RenderDiff(l:diff)
    endfor
endfunction

" Append a unified diff to the chat buffer, one line at a time, with
" per-line highlight groups so additions/removals/hunks are color-coded.
function! LLMAgent_RenderDiff(diff)
    let l:buf = bufnr('LLMAgent-Chat')
    if l:buf < 0
        return
    endif
    let l:cur_win = winnr()
    let l:chat_win = bufwinnr(l:buf)
    if l:chat_win != winnr()
        execute l:chat_win . 'wincmd w'
    endif
    setlocal modifiable
    let l:lines = split(a:diff, "\n", 1)
    for l:line in l:lines
        call append('$', l:line)
        let l:ln = line('$')
        let l:hi = ''
        if l:line =~# '^@@'
            let l:hi = 'LLMAgentHiDiffHunk'
        elseif l:line =~# '^---\|^+++'
            let l:hi = 'LLMAgentHiDiffFile'
        elseif l:line =~# '^+'
            let l:hi = 'LLMAgentHiDiffAdd'
        elseif l:line =~# '^-'
            let l:hi = 'LLMAgentHiDiffDel'
        endif
        if !empty(l:hi)
            call matchaddpos(l:hi, [[l:ln, 1, len(l:line)]], 10, -1, {'window': l:chat_win})
        endif
    endfor
    normal! G
    setlocal nomodifiable
    execute l:cur_win . 'wincmd w'
    redraw
endfunction

function! LLMAgent_SidebarShowApproval(write_list)
    " Show approval prompt in the input area
    let l:input_buf = bufnr('LLMAgent-Input')
    if l:input_buf < 0
        return
    endif
    let l:cur_win = winnr()
    let l:input_win = bufwinnr(l:input_buf)
    execute l:input_win . 'wincmd w'

    " Save the normal input state
    let s:llm_agent_saved_input = getbufline(l:input_buf, 1, '$')

    " Write approval prompt to input buffer. The frame width adapts to the
    " longest content line so long paths don't get clipped. Content is ASCII
    " (1 cell/byte); box-drawing chars are 1 cell each.
    let l:rows = ['APPROVE ' . len(a:write_list) . ' write(s):']
    for l:entry in a:write_list
        call add(l:rows, '  ' . l:entry['path'] . ' (' . len(l:entry['content']) . ' bytes)')
    endfor
    call add(l:rows, '')
    call add(l:rows, 'Enter=apply  q=reject')
    " inner = number of '─' per border edge. Border total = inner + 2 cells
    " (two corners). Content total = len + 4 cells (two '│' plus two spaces).
    " Match them: inner = max(len + 2). Also fill the whole input window so
    " the box hugs the sidebar edge instead of a narrow content-sized box.
    let l:inner = 0
    for l:r in l:rows
        let l:inner = max([l:inner, len(l:r) + 2])
    endfor
    let l:inner = max([l:inner, winwidth(l:input_win) - 2])
    let l:top = '┌' . repeat('─', l:inner) . '┐'
    let l:bot = '└' . repeat('─', l:inner) . '┘'
    setlocal modifiable
    %delete _
    call setline(1, l:top)
    let l:row = 2
    for l:r in l:rows
        let l:pad = l:inner - len(l:r) - 2
        call setline(l:row, '│ ' . l:r . repeat(' ', l:pad) . ' │')
        let l:row += 1
    endfor
    call setline(l:row, l:bot)
    setlocal nomodifiable

    " Override input keymaps for approval
    silent! nunmap <buffer> <CR>
    nnoremap <buffer> <silent> <CR> :call LLMAgent_SidebarApprove()<CR>
    nnoremap <buffer> <silent> q :call LLMAgent_SidebarReject()<CR>
    nnoremap <buffer> <silent> <Esc> :call LLMAgent_SidebarReject()<CR>

    execute l:cur_win . 'wincmd w'
endfunction

function! LLMAgent_SidebarApprove()
    call LLMAgent_SidebarLog('Applied ' . len(s:llm_agent_write_list) . ' write(s)', 'System')
    call LLMAgent_ApplyWrites(s:llm_agent_write_list)
    call LLMAgent_RestoreInputKeymaps()
endfunction

function! LLMAgent_SidebarReject()
    call LLMAgent_SidebarLog('Writes rejected (' . len(s:llm_agent_write_list) . ' file(s))', 'System')
    call LLMAgent_RestoreInputKeymaps()
endfunction

function! LLMAgent_RestoreInputKeymaps()
    " Restore input buffer to normal editable state
    let l:input_buf = bufnr('LLMAgent-Input')
    if l:input_buf < 0
        return
    endif
    let l:cur_win = winnr()
    let l:input_win = bufwinnr(l:input_buf)
    execute l:input_win . 'wincmd w'

    silent! nunmap <buffer> <CR>
    silent! nunmap <buffer> q
    silent! nunmap <buffer> <Esc>
    nnoremap <buffer> <silent> <CR> :call LLMAgent_SendInput()<CR>

    setlocal modifiable
    %delete _

    execute l:cur_win . 'wincmd w'
endfunction

function! LLMAgent_ClearChat()
    let l:buf = bufnr('LLMAgent-Chat')
    if l:buf < 0
        return
    endif
    let l:cur_win = winnr()
    let l:chat_win = bufwinnr(l:buf)
    execute l:chat_win . 'wincmd w'
    setlocal modifiable
    %delete _
    call setline(1, LLMAgent_StatusLine())
    call append(1, '')
    setlocal nomodifiable
    execute l:cur_win . 'wincmd w'
    let s:llm_agent_messages = []
    call LLMAgent_SidebarLog('Chat cleared', 'System')
endfunction

function! LLMAgent_ContinueChat(user_text)
    " In-flight guard (api backend): don't append a follow-up while a curl job
    " is running — it would collide on shared state. ACP has its own pending
    " state and is unaffected (s:llm_agent_api_job stays v:null there).
    if LLMAgent_JobRunning(s:llm_agent_api_job)
        call LLMAgent_SidebarLog('A turn is already running; use :LLMStop to cancel.', 'Warning')
        return
    endif
    if empty(s:llm_agent_messages)
        " No prior conversation; start a new agent session
        let s:llm_agent_messages = [
            \ {'role': 'system', 'content': LLMAgent_GetAgentSystemPrompt()},
            \ {'role': 'user', 'content': a:user_text}
            \ ]
    else
        call add(s:llm_agent_messages, {'role': 'user', 'content': a:user_text})
    endif
    call LLMAgent_RunWithTools('')
endfunction

" Final step of an agent turn: log the assistant's reply to the chat, then
" route any queued file writes through the user's approval / apply / skip
" flow. Callers can pass an empty a:content if they only want to flush the
" write list (e.g. when bailing out of the tool loop after max rounds).
function! LLMAgent_FinishAgentTurn(content)
    if !empty(a:content)
        call LLMAgent_SidebarLog(a:content, 'Agent')
    endif
    if empty(s:llm_agent_write_list)
        return
    endif
    if g:llm_agent_tool_confirm
        call LLMAgent_ShowApprovalDiff(s:llm_agent_write_list)
        call LLMAgent_SidebarShowApproval(s:llm_agent_write_list)
    else
        call LLMAgent_SidebarLog('Applying ' . len(s:llm_agent_write_list) . ' write(s)...', 'System')
        call LLMAgent_ApplyWrites(s:llm_agent_write_list)
    endif
endfunction

function! LLMAgent_RunWithTools(prompt)
    " Dispatch to the ACP backend.
    if g:llm_agent_backend == 'acp'
        call LLMAgent_RunWithToolsACP(a:prompt)
        return
    endif

    " In-flight guard: don't start a second turn while a curl job is running.
    " ACP has its own pending state and is handled by its own backend.
    if LLMAgent_JobRunning(s:llm_agent_api_job)
        call LLMAgent_SidebarLog('A turn is already running; use :LLMStop to cancel.', 'Warning')
        return
    endif

    let s:llm_agent_response_text = ''

    " Initialize messages if a prompt is given (new conversation)
    if !empty(a:prompt)
        let s:llm_agent_messages = [
            \ {'role': 'system', 'content': LLMAgent_GetAgentSystemPrompt()},
            \ {'role': 'user', 'content': a:prompt}
            \ ]
    endif

    let s:llm_agent_write_list = []
    let s:llm_agent_turn = 0
    let s:llm_agent_empty_count = 0
    let s:llm_agent_tools = LLMAgent_GetToolDefinitions()
    call LLMAgent_NextTurn()
endfunction

" Kick off the next agent turn (or the max-rounds final summary). Each turn
" yields to Vim's event loop while the curl job runs; LLMAgent_HandleAPIResponse
" resumes the loop when the response arrives.
function! LLMAgent_NextTurn()
    " Refresh the system message so the agent sees the file that is focused
    " now, not the one that was focused when the conversation started.
    let s:llm_agent_messages = LLMAgent_FreshSystemMessages(s:llm_agent_messages)
    let s:llm_agent_messages = LLMAgent_CompactHistory(s:llm_agent_messages)
    if s:llm_agent_turn >= g:llm_agent_tool_max_rounds
        call LLMAgent_SidebarLog('max rounds reached, asking for summary...', 'System')
        call add(s:llm_agent_messages, {'role': 'user', 'content': 'You have reached the limit of tool calls. Summarize what you found and any changes you made. Do NOT call any more tools.'})
        call LLMAgent_APIRequestAsync(s:llm_agent_messages, [], function('LLMAgent_HandleFinalResponse'))
        return
    endif
    call LLMAgent_BeginThinking('thinking... (' . (s:llm_agent_turn + 1) . '/' . g:llm_agent_tool_max_rounds . ')')
    let s:llm_agent_turn += 1
    call LLMAgent_APIRequestAsync(s:llm_agent_messages, s:llm_agent_tools, function('LLMAgent_HandleAPIResponse'))
endfunction

" Resume after an API response in the tool loop. Replaces the body of the old
" synchronous for-loop: on error stop; else either run tool calls and continue,
" or treat it as the final answer and finish the turn.
function! LLMAgent_HandleAPIResponse(data)
    call LLMAgent_StopSpinner()
    if has_key(a:data, 'error')
        call LLMAgent_SidebarLog(a:data['error'], 'Error')
        return
    endif

    " An empty/missing choices array (content-filter, length-capped, some
    " server quirks) is the same class of "nothing output" as an empty reply.
    " Guard it instead of crashing on a:data['choices'][0].
    let l:message = LLMAgent_ResponseMessage(a:data)
    let l:has_tools = has_key(l:message, 'tool_calls') && !empty(l:message['tool_calls'])
    let l:content = get(l:message, 'content', '')
    let l:has_text = LLMAgent_MessageHasText(l:message)

    if l:has_tools
        let s:llm_agent_empty_count = 0
        call add(s:llm_agent_messages, l:message)

        for l:tool_call in l:message['tool_calls']
            let l:tool_name = l:tool_call['function']['name']
            " Arguments normally arrive as a JSON string (OpenAI spec), but
            " some servers send a pre-parsed object. Decode defensively via
            " LLMAgent_ParseToolArgs: a malformed arguments string must NOT
            " crash the turn with an uncaught E474.
            let l:parsed = LLMAgent_ParseToolArgs(get(l:tool_call['function'], 'arguments', ''))
            let l:tool_args = get(l:parsed, 'args', {})
            let l:args_err = get(l:parsed, 'error', '')

            " Log the tool call
            call LLMAgent_SidebarLog(l:tool_name . '(' . LLMAgent_ToolArgsSummary(l:tool_args) . ')', 'Tool')

            " Debug: record what the LLM asked for.
            let l:_evt = {}
            let l:_evt.kind = 'tool_call'
            let l:_evt.tool = l:tool_name
            let l:_evt.args = l:tool_args
            let l:_evt.id = get(l:tool_call, 'id', '')
            call LLMAgent_DebugLog(l:_evt)

            if !empty(l:args_err)
                " Could not parse arguments: report the error back to the model
                " as a tool result so it can retry, instead of throwing E474.
                call LLMAgent_SidebarLog(l:args_err, 'Error')
                let l:_evt = {'kind': 'tool_result', 'tool': l:tool_name, 'ok': 0, 'result_preview': l:args_err}
                call LLMAgent_DebugLog(l:_evt)
                let l:result_text = 'Error: ' . l:args_err . '. Please resend ' . l:tool_name . ' with valid JSON arguments.'
            else
                let l:tool_result = LLMAgent_ExecuteTool(l:tool_name, l:tool_args)
                let l:result_text = LLMAgent_FormatToolResult(l:tool_name, l:tool_result)

                " Debug: record what we sent back.
                let l:_evt = {}
                let l:_evt.kind = 'tool_result'
                let l:_evt.tool = l:tool_name
                let l:_evt.ok = get(l:tool_result, 'ok', -1)
                let l:_evt.result_preview = strpart(l:result_text, 0, 2000)
                let l:_evt.result_len = len(l:result_text)
                call LLMAgent_DebugLog(l:_evt)

                " Log truncated result in the sidebar (strip newlines to keep
                " the chat narrow). The full text still goes back to the LLM.
                let l:display = substitute(l:result_text, '\n', ' ', 'g')
                if len(l:display) > 80
                    let l:display = strpart(l:display, 0, 80) . '...'
                endif
                call LLMAgent_SidebarLog(l:display, 'Result')
            endif

            call add(s:llm_agent_messages, {
                \ 'role': 'tool',
                \ 'tool_call_id': get(l:tool_call, 'id', ''),
                \ 'content': l:result_text
                \ })
        endfor

        " Tools ran; start the next turn (async — returns to the event loop).
        call LLMAgent_NextTurn()
    elseif l:has_text
        " Final response - no more tool calls and we have a real answer.
        let s:llm_agent_empty_count = 0
        let s:llm_agent_response_text = get(l:message, 'content', '')
        call add(s:llm_agent_messages, l:message)
        call LLMAgent_FinishAgentTurn(s:llm_agent_response_text)
    else
        " Nothing usable: no tool calls and no text (or no choices at all).
        " Don't silently finish with empty content. Nudge the model to recover,
        " bounded by a consecutive-empty counter so it can't loop forever (the
        " max_rounds ceiling bounds it too). The nudge reuses the turn slot
        " this empty response consumed, so it does not burn extra budget:
        " NextTurn re-increments and re-checks the ceiling.
        let s:llm_agent_empty_count += 1
        if s:llm_agent_empty_count <= 2
            call LLMAgent_SidebarLog('empty response, retrying (' . s:llm_agent_empty_count . '/2)...', 'System')
            call add(s:llm_agent_messages, {'role': 'user', 'content': 'Your last response was empty. Either call a tool to make progress, or give your final text answer. Do not return an empty reply.'})
            let s:llm_agent_turn -= 1
            call LLMAgent_NextTurn()
        else
            call LLMAgent_SidebarLog('model produced no usable output after retries, stopping.', 'Error')
            call LLMAgent_FinishAgentTurn('')
        endif
    endif
endfunction

" Resume after the max-rounds final summary request.
function! LLMAgent_HandleFinalResponse(data)
    call LLMAgent_StopSpinner()
    let l:message = has_key(a:data, 'error') ? {} : LLMAgent_ResponseMessage(a:data)
    if !empty(l:message)
        let s:llm_agent_response_text = get(l:message, 'content', '')
        call add(s:llm_agent_messages, l:message)
    elseif has_key(a:data, 'error')
        call LLMAgent_SidebarLog(a:data['error'], 'Error')
    else
        call LLMAgent_SidebarLog('LLM stopped responding.', 'Error')
    endif
    call LLMAgent_FinishAgentTurn(s:llm_agent_response_text)
endfunction

function! LLMAgent_ApplyWrites(write_list)
    let l:written = {}
    for l:entry in a:write_list
        let l:dir = fnamemodify(l:entry['path'], ':h')
        if !empty(l:dir) && !isdirectory(l:dir)
            call mkdir(l:dir, 'p')
        endif
        let l:lines = split(l:entry['content'], '\n')
        call writefile(l:lines, l:entry['path'])
        let l:written[l:entry['path']] = 1
        " The file changed after the model's last read: revoke the read-first
        " allowance so a stale patch is refused until the model re-reads it.
        if has_key(s:llm_agent_read_files, l:entry['path'])
            call remove(s:llm_agent_read_files, l:entry['path'])
        endif
        echo 'LLMAgent: wrote ' . l:entry['path'] . ' (' . len(l:entry['content']) . ' bytes)'
    endfor
    " Written paths are no longer pending.
    let l:remaining = []
    for l:entry in s:llm_agent_write_list
        if !has_key(l:written, l:entry['path'])
            call add(l:remaining, l:entry)
        endif
    endfor
    let s:llm_agent_write_list = l:remaining
    call LLMAgent_ReloadWrittenBuffers(a:write_list)
endfunction

function! LLMAgent_ReloadWrittenBuffers(write_list)
    " Collect written paths as absolute paths for comparison
    let l:written_paths = {}
    for l:entry in a:write_list
        let l:abs = fnamemodify(l:entry['path'], ':p')
        let l:written_paths[l:abs] = 1
    endfor

    for l:i in range(1, bufnr('$'))
        if !buflisted(l:i)
            continue
        endif
        let l:buf_path = fnamemodify(bufname(l:i), ':p')
        if !has_key(l:written_paths, l:buf_path)
            continue
        endif
        " This buffer corresponds to a written file
        if getbufvar(l:i, '&modified')
            call LLMAgent_SidebarLog('Buffer ' . bufname(l:i) . ' has unsaved changes — save before reload', 'Warning')
        else
            " Reload the buffer silently
            let l:cur_win = winnr()
            let l:buf_win = bufwinnr(l:i)
            if l:buf_win > 0
                execute l:buf_win . 'wincmd w'
                edit!
                execute l:cur_win . 'wincmd w'
            endif
        endif
    endfor
endfunction

" Reload every open buffer whose file content differs from what's on disk.
" Used after an ACP turn, where the agent (e.g. opencode) writes files
" directly to disk and bypasses our write queue, so the Vim buffers go
" stale. Skips buffers with unsaved local changes (warns instead).
" Compares content (not mtime) so it also catches same-second writes.
function! LLMAgent_ReloadChangedBuffers()
    for l:i in range(1, bufnr('$'))
        if !buflisted(l:i)
            continue
        endif
        let l:path = bufname(l:i)
        if empty(l:path) || !filereadable(l:path)
            continue
        endif
        if getbufvar(l:i, '&modified')
            " Unsaved local edits: don't clobber them.
            continue
        endif
        " Compare the buffer's lines against the file on disk.
        let l:buf_lines = getbufline(l:i, 1, '$')
        let l:disk_lines = readfile(l:path)
        if l:buf_lines ==# l:disk_lines
            continue
        endif
        " Reload the buffer silently.
        let l:cur_win = winnr()
        let l:buf_win = bufwinnr(l:i)
        if l:buf_win > 0
            execute l:buf_win . 'wincmd w'
            edit!
            execute l:cur_win . 'wincmd w'
        endif
    endfor
endfunction

function! LLMAgent_Execute(action, context, user_input, mode)
    let l:system_prompt = LLMAgent_GetAgentSystemPrompt()

    " Build user prompt based on action. Only 'explain', 'trace', and 'ask'
    " are wired to commands (LLMAskExplain / LLMAskTrace / LLMAsk).
    if a:action == 'explain'
        let l:prompt = g:llm_agent_prompt_explain . "\n" . a:context
    elseif a:action == 'trace'
        let l:prompt = g:llm_agent_prompt_trace . "\n" . a:context
    else
        " 'ask' - user provides free-form prompt, context attached if present
        let l:prompt = a:user_input
        if !empty(a:context)
            let l:prompt .= "\n\nContext:\n" . a:context
        endif
    endif

    echo 'LLMAgent: thinking...'

    " Build source info for accept. Prefer the working buffer pinned by the
    " command, but fall back to the current buffer (which may differ if the
    " user switched windows between command and result). Capture this BEFORE
    " the async dispatch: the response arrives later when cursor/'< may have
    " moved.
    let l:source_buf = exists('s:llm_agent_working_buf') && bufexists(s:llm_agent_working_buf)
        \ ? s:llm_agent_working_buf
        \ : bufnr('%')
    if a:mode == 'write'
        let l:source_range = [line('.'), col('.')]
    elseif a:mode == 'replace'
        " source_range will be overridden by the command functions
        let l:source_range = [line("'<"), line("'>")]
    else
        let l:source_range = [line('.'), col('.')]
    endif

    if g:llm_agent_backend == 'api'
        " Async, non-blocking: stash the display params for the callback, then
        " return control to Vim while curl runs.
        if LLMAgent_JobRunning(s:llm_agent_api_job)
            call LLMAgent_SidebarLog('A turn is already running; use :LLMStop to cancel.', 'Warning')
            return
        endif
        let s:llm_agent_single_ctx = {'source_buf': l:source_buf, 'source_range': l:source_range, 'mode': a:mode}
        let l:messages = [
            \ {'role': 'system', 'content': l:system_prompt},
            \ {'role': 'user', 'content': l:prompt}
            \ ]
        " One-shot: no tools are passed (empty list), so the model can only
        " answer from the snippet in the prompt. For cross-file exploration
        " (e.g. tracing a function into another file) the 'acp' backend is
        " better — its agent has its own tools.
        call LLMAgent_BeginThinking()
        call LLMAgent_APIRequestAsync(l:messages, [], function('LLMAgent_OnSingleResponse'))
        return
    endif

    " ACP backend: one-shot query via the ACP session (async), then display
    " the result through the same accept/replace window as the api path.
    let l:full_prompt = l:system_prompt . "\n\n" . l:prompt
    let s:acp_oneshot_ctx = {'source_buf': l:source_buf, 'source_range': l:source_range, 'mode': a:mode}
    call LLMAgent_ACPOneShot(l:full_prompt, function('LLMAgent_OnACPOneShotResponse'))
endfunction

" Async callback for the single-shot (ask/explain/write) path on the ACP
" backend. Opens the display window with the response using the params
" stashed in s:acp_oneshot_ctx by LLMAgent_Execute.
function! LLMAgent_OnACPOneShotResponse(result)
    let l:ctx = s:acp_oneshot_ctx
    let s:acp_oneshot_ctx = {}
    if has_key(a:result, 'error')
        echo 'LLMAgent error: ' . LLMAgent_ToString(a:result['error'])
        return
    endif
    redraw
    call LLMAgent_DisplayOpen(a:result['content'], l:ctx['source_buf'], l:ctx['source_range'], l:ctx['mode'])
endfunction

" Async callback for the single-shot (ask/explain/write) path on the api
" backend. Opens the display window with the response using the params stashed
" in s:llm_agent_single_ctx by LLMAgent_Execute.
function! LLMAgent_OnSingleResponse(data)
    call LLMAgent_StopSpinner()
    let l:ctx = s:llm_agent_single_ctx
    let s:llm_agent_single_ctx = {}
    if has_key(a:data, 'error')
        echo 'LLMAgent error: ' . LLMAgent_ToString(a:data['error'])
        return
    endif
    let l:message = LLMAgent_ResponseMessage(a:data)
    if empty(l:message)
        echo 'LLMAgent error: empty response'
        return
    endif
    redraw
    call LLMAgent_DisplayOpen(get(l:message, 'content', ''), l:ctx['source_buf'], l:ctx['source_range'], l:ctx['mode'])
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Public Commands
""""""""""""""""""""""""""""""""""""""""""""""""""""""

" LLMChat - Open the chat sidebar (tool-enabled AI agent: read_file,
" write_file, ls, find, grep, list_buffers).
command! -nargs=? -range LLMChat call LLMAgent_CommandChat(<q-args>)
function! LLMAgent_CommandChat(args)
    let l:buf = bufnr('%')
    let l:sel = LLMAgent_CaptureSelection()
    let l:prompt = a:args

    " If no args, check for input prompt
    if empty(l:prompt)
        let l:prompt = input('LLM Chat: ')
    endif

    " Empty prompt with no selection = open empty chat sidebar
    if empty(l:prompt) && l:sel['mode'] ==# 'none'
        let s:llm_agent_working_buf = l:buf
        call LLMAgent_Reset()
        call LLMAgent_SidebarOpen()
        return
    endif

    if empty(l:prompt)
        return
    endif

    " Attach a structured location block so the LLM knows the file, range, and
    " line numbers — not just a blob of selected text.
    let l:loc = LLMAgent_BuildLocationContext(l:buf, l:sel['line1'], l:sel['line2'], l:sel['mode'])
    if !empty(l:loc)
        let l:prompt .= "\n\n" . l:loc
    endif

    let s:llm_agent_working_buf = l:buf
    call LLMAgent_Reset()
    call LLMAgent_SidebarOpen()
    call LLMAgent_SidebarLog(l:prompt, 'You')
    call LLMAgent_RunWithTools(l:prompt)
endfunction

" LLMAsk - Free-form question, optional visual selection as context
command! -nargs=? -range LLMAsk call LLMAgent_CommandAsk(<q-args>)
function! LLMAgent_CommandAsk(args)
    let l:buf = bufnr('%')
    let s:llm_agent_working_buf = l:buf
    let l:sel = LLMAgent_CaptureSelection()
    let l:prompt = a:args
    if empty(l:prompt)
        let l:prompt = input('LLM Ask: ')
    endif
    if empty(l:prompt)
        return
    endif
    let l:loc = LLMAgent_BuildLocationContext(l:buf, l:sel['line1'], l:sel['line2'], l:sel['mode'])
    if !empty(l:loc)
        let l:prompt .= "\n\n" . l:loc
    endif
    call LLMAgent_Execute('ask', '', l:prompt, 'view')
endfunction

" LLMAskExplain - One-shot: explain selected code or word under cursor.
command! -range LLMAskExplain call LLMAgent_CommandExplain()
function! LLMAgent_CommandExplain()
    let l:buf = bufnr('%')
    let s:llm_agent_working_buf = l:buf
    let l:sel = LLMAgent_CaptureSelection()
    if l:sel['mode'] ==# 'none'
        " No visual selection — explain the cursor line
        let l:line = line('.')
        let l:ctx = getline(l:line)
        if empty(l:ctx)
            echo 'LLMAgent: nothing to explain'
            return
        endif
        let l:loc = LLMAgent_BuildLocationContext(l:buf, l:line, l:line, 'cursor')
        call LLMAgent_Execute('explain', l:loc, '', 'view')
        return
    endif
    let l:loc = LLMAgent_BuildLocationContext(l:buf, l:sel['line1'], l:sel['line2'], 'range')
    if empty(l:loc)
        echo 'LLMAgent: nothing to explain'
        return
    endif
    call LLMAgent_Execute('explain', l:loc, '', 'view')
endfunction

" LLMAskTrace - One-shot: trace the call path / functions / variables of the
" selected code or word under cursor.
command! -range LLMAskTrace call LLMAgent_CommandTrace()
function! LLMAgent_CommandTrace()
    let l:buf = bufnr('%')
    let s:llm_agent_working_buf = l:buf
    let l:sel = LLMAgent_CaptureSelection()
    if l:sel['mode'] ==# 'none'
        " No visual selection — trace the cursor line
        let l:line = line('.')
        let l:ctx = getline(l:line)
        if empty(l:ctx)
            echo 'LLMAgent: nothing to trace'
            return
        endif
        let l:loc = LLMAgent_BuildLocationContext(l:buf, l:line, l:line, 'cursor')
        call LLMAgent_Execute('trace', l:loc, '', 'view')
        return
    endif
    let l:loc = LLMAgent_BuildLocationContext(l:buf, l:sel['line1'], l:sel['line2'], 'range')
    if empty(l:loc)
        echo 'LLMAgent: nothing to trace'
        return
    endif
    call LLMAgent_Execute('trace', l:loc, '', 'view')
endfunction

" LLMChatReset - Wipe in-memory conversation state (multi-turn history,
" write queue, working-buffer pin). The sidebar display buffer is preserved;
" use :LLMChatClear to wipe that too.
command! LLMChatReset call LLMAgent_Reset() | call LLMAgent_SidebarLog('Session reset (history cleared)', 'System')

" LLMChatStop - Cancel an in-flight agent turn (the async curl job) and
" free the tool loop so a new turn can start immediately.
command! LLMChatStop call LLMAgent_Stop()

" LLMChatClear - Clear chat history (sidebar display only).
command! LLMChatClear call LLMAgent_ClearChat()

" LLMChatDebug [on|off|path] - Toggle or set the debug log location. When
" on, every API request/response and every tool call is appended as a JSON
" line to the log file, so you can share the log to debug misbehavior.
command! -nargs=? LLMChatDebug call LLMAgent_DebugCmd(<q-args>)
function! LLMAgent_DebugCmd(arg)
    if a:arg ==# 'off' || a:arg ==# '0'
        let g:llm_agent_debug = 0
        echo 'LLMAgent debug logging: OFF'
        return
    endif
    if a:arg ==# 'on'
        let g:llm_agent_debug = 1
    elseif !empty(a:arg)
        let g:llm_agent_debug_file = expand(a:arg)
        let g:llm_agent_debug = 1
    elseif empty(g:llm_agent_debug_file)
        " First-time :LLMDebug: pick a default in cwd.
        let g:llm_agent_debug_file = getcwd() . '/llmagent-debug.jsonl'
        let g:llm_agent_debug = 1
    else
        let g:llm_agent_debug = !g:llm_agent_debug
    endif
    if g:llm_agent_debug
        " Truncate the log so each :LLMDebug session starts fresh.
        try | call writefile([], g:llm_agent_debug_file) | catch | endtry
        echo 'LLMAgent debug logging: ON -> ' . g:llm_agent_debug_file
    else
        echo 'LLMAgent debug logging: OFF (file kept at ' . g:llm_agent_debug_file . ')'
    endif
endfunction

" LLMBackend [api|acp] - Switch the active backend at runtime. With no
" argument, show the current backend. Switching stops any in-flight turn and
" resets the conversation history, since the two backends keep incompatible
" state (structured messages vs. a flattened ACP prompt).
command! -nargs=? LLMBackend call LLMAgent_SetBackend(<q-args>)
function! LLMAgent_SetBackend(name)
    if empty(a:name)
        echo 'Current backend: ' . g:llm_agent_backend . ' (api|acp)'
        return
    endif
    if a:name !=# 'api' && a:name !=# 'acp'
        echo 'Unknown backend: ' . a:name . ' (available: api, acp)'
        return
    endif
    if a:name ==# g:llm_agent_backend
        echo 'Backend already: ' . a:name
        return
    endif
    call LLMAgent_Stop()
    call LLMAgent_Reset()
    let g:llm_agent_backend = a:name
    echo 'Backend switched to: ' . a:name
endfunction

" LLMModel [name] - Switch the active model at runtime. With no argument, show
" the current model. The conversation history is kept; only the model used for
" the next turn changes.
command! -nargs=? LLMModel call LLMAgent_SetModel(<q-args>)
function! LLMAgent_SetModel(name)
    if empty(a:name)
        echo 'Current model: ' . g:llm_agent_model
        return
    endif
    let g:llm_agent_model = a:name
    echo 'Model switched to: ' . a:name
endfunction

" LLMChatToggle - Toggle sidebar open/close.
command! LLMChatToggle call LLMAgent_ToggleSidebar()
function! LLMAgent_ToggleSidebar()
    let l:chat_buf = bufnr('LLMAgent-Chat')
    if l:chat_buf > 0
        let l:chat_win = bufwinnr(l:chat_buf)
        if l:chat_win > 0
            " Sidebar is visible, close it
            execute l:chat_win . 'wincmd c'
            let l:input_buf = bufnr('LLMAgent-Input')
            if l:input_buf > 0
                let l:input_win = bufwinnr(l:input_buf)
                if l:input_win > 0
                    execute l:input_win . 'wincmd c'
                endif
            endif
            return
        endif
    endif
    " Sidebar not visible, open it
    call LLMAgent_SidebarOpen()
endfunction

" LLMAgentSet [name] - Switch the active agent persona (assistant, debugger,
" reviewer). With no argument, show the current agent. The conversation
" history is kept; only the system prompt for the next turn changes.
command! -nargs=? LLMAgentSet call LLMAgent_SetAgent(<q-args>)
function! LLMAgent_SetAgent(name)
    if empty(a:name)
        echo 'Current agent: ' . s:llm_agent_current . ' (available: ' . join(keys(s:llm_agent_roles), ', ') . ')'
        return
    endif
    if !has_key(s:llm_agent_roles, a:name)
        echo 'Unknown agent: ' . a:name . ' (available: ' . join(keys(s:llm_agent_roles), ', ') . ')'
        return
    endif
    let s:llm_agent_current = a:name
    call LLMAgent_RefreshTitle()
    echo 'Agent switched to: ' . a:name
endfunction

" Cycle to the next agent persona (assistant -> debugger -> reviewer -> ...).
" Bound to Shift+Tab in the sidebar panels.
function! LLMAgent_CycleAgent()
    let l:names = keys(s:llm_agent_roles)
    let l:idx = index(l:names, s:llm_agent_current)
    let l:next = l:names[(l:idx + 1) % len(l:names)]
    call LLMAgent_SetAgent(l:next)
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Keymaps
""""""""""""""""""""""""""""""""""""""""""""""""""""""

if g:llm_agent_enable_keymaps
    " Visual mode - operate on selection
    xnoremap <silent> <Leader>la :<C-u>LLMAsk<CR>
    xnoremap <silent> <Leader>le :<C-u>LLMAskExplain<CR>
    xnoremap <silent> <Leader>lg :<C-u>LLMChat<CR>

    " Normal mode
    nnoremap <silent> <Leader>la :LLMAsk<CR>
    nnoremap <silent> <Leader>le :LLMAskExplain<CR>
    nnoremap <silent> <Leader>lg :LLMChat<CR>
endif

" Restore the user's 'cpoptions'.
let &cpoptions = s:save_cpo
unlet s:save_cpo
