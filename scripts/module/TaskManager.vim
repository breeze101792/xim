" File: TaskManager.vim
" Description: Manage and run user-defined command tasks asynchronously.
"
" Scopes (low -> high precedence):
"   default  - built-in tasks shipped with this module (build, clean)
"   user     - ~/.vimrc after `so ~/.vim/vim-ide.vim` (Vim), or
"              $IDE_ENV_CONFIG_PATH/TaskManagerUser.vim (~/.vim/TaskManagerUser.vim)
"              which is sourced automatically on Vim and Neovim
"   project  - <project>/.vimproject/proj.vim (sourced per project root)
"
" Effective task resolution merges default -> user -> project field by field:
"   cmd, cwd, mode, errorformat : higher scope replaces lower when present
"   env                         : keys merged, higher scope wins per key
" Re-defining the same name in the same scope (and project root) replaces that
" entry. Project tasks are stored per project root and cleared for that root
" before each proj.vim source (TaskManager_BeginProjectLoad).
"
" Definition:
"   TaskDefine(scope, name, spec)
"     scope : 'default' | 'user' | 'project'
"     name  : [A-Za-z0-9_.-]+
"     spec  : {
"       'cmd': 'make -j8' | ['make', '-j8'],   " required effective
"       'cwd': 'subdir' | '/abs/path',         " default: project root
"       'mode': 'quickfix' | 'terminal',       " default: quickfix
"       'errorformat': '%f:%l:%c: %m',         " default: &errorformat
"       'env': {'KEY': 'VALUE'},               " default: {}
"     }
"   Example (~/.vim/TaskManagerUser.vim):
"     call TaskDefine('user', 'flash', {
"         \ 'cmd': 'openocd -f board.cfg -c "program fw.elf verify reset exit"',
"         \ 'mode': 'terminal',
"         \ })
"   Example (.vimproject/proj.vim):
"     call TaskDefine('project', 'build', {
"         \ 'cmd': 'make -j8',
"         \ 'errorformat': '%f:%l:%c: %m',
"         \ })
"
" Commands:
"   :TaskRun [name]   run task asynchronously; no name opens a scope-labelled picker
"   :TaskList         show effective tasks; press Enter on a row to close the
"                     list window and run that task
"   :TaskStop         send terminate signal to the active task
"   :TaskStop!        force kill (SIGKILL) and clear active state immediately
"   :TaskOutput       reopen last output (quickfix list or terminal buffer)
"
" Output:
"   quickfix (default): captures stdout/stderr, creates a new quickfix list
"     titled 'Task: <name>'; relative filenames are resolved against the task
"     working directory; opens quickfix window on nonzero exit.
"   terminal: bottom horizontal split (height 15) terminal buffer that stays
"     open after exit.
"
" Notes:
"   - One task runs at a time.
"   - State lives in g:taskmanager_state and survives :Reload.
"   - Pure helpers (TaskManager_Resolve, TaskManager_List,
"     TaskManager_ParseOutput, ...) are public for tests.
"   - Tests: scripts/module/test/TaskManager_test.vim
"
" Supported: Vim 9.x, Neovim 0.12 (tested); Vim 8.2+/Neovim 0.10+ intended.

let s:save_cpo = &cpoptions
set cpoptions-=C

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Settings
""""""""""""""""""""""""""""""""""""""""""""""""""""""

let s:SCOPES = ['default', 'user', 'project']
let s:VALID_KEYS = ['cmd', 'cwd', 'mode', 'errorformat', 'env']
let s:MODES = ['quickfix', 'terminal']
let s:VALID_NAME_PATTERN = '^[A-Za-z0-9_.-]\+$'
let s:PROJECT_MARKERS = ['.vimproject', '.repo', '.git']
let s:QUICKFIX_HEIGHT = 10
let s:TERMINAL_HEIGHT = 15
let s:LIST_HEIGHT = 10
let s:LIST_BUFFER_NAME = 'TaskManager://list'
let s:MAX_STACK_WALK = 9999
let s:MAX_WALK_STEPS = 1000
let s:MISSING_CMD = '<missing cmd>'
let s:ERROR_PREFIX = 'TaskManager: '
let s:USER_CONFIG_NAME = 'TaskManagerUser.vim'
let s:STOPPED_SENTINEL = -2

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Private helpers
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! s:Error(msg) abort
    echohl ErrorMsg
    echomsg s:ERROR_PREFIX . a:msg
    echohl None
endfunction

function! s:NormalizePath(path) abort
    let l:path = fnamemodify(a:path, ':p')
    if len(l:path) > 1
        let l:path = substitute(l:path, '/\+$', '', '')
    endif
    return l:path
endfunction

function! s:ValidateSpec(spec) abort
    if type(a:spec) != v:t_dict
        return 'spec must be a dict'
    endif
    for l:key in keys(a:spec)
        if index(s:VALID_KEYS, l:key) < 0
            return "unknown field '" . l:key . "'"
        endif
    endfor
    if has_key(a:spec, 'cmd')
        let l:cmd = a:spec.cmd
        if type(l:cmd) == v:t_string
            if empty(l:cmd)
                return 'cmd: must be a non-empty string or list'
            endif
        elseif type(l:cmd) == v:t_list
            if empty(l:cmd)
                return 'cmd: list must not be empty'
            endif
            for l:part in l:cmd
                if type(l:part) != v:t_string || empty(l:part)
                    return 'cmd: list items must be non-empty strings'
                endif
            endfor
        else
            return 'cmd: must be a string or list'
        endif
    endif
    if has_key(a:spec, 'cwd')
        if type(a:spec.cwd) != v:t_string || empty(a:spec.cwd)
            return 'cwd: must be a non-empty string'
        endif
    endif
    if has_key(a:spec, 'mode')
        if type(a:spec.mode) != v:t_string || index(s:MODES, a:spec.mode) < 0
            return 'mode: must be quickfix or terminal'
        endif
    endif
    if has_key(a:spec, 'errorformat')
        if type(a:spec.errorformat) != v:t_string || empty(a:spec.errorformat)
            return 'errorformat: must be a non-empty string'
        endif
    endif
    if has_key(a:spec, 'env')
        if type(a:spec.env) != v:t_dict
            return 'env: must be a dict'
        endif
        for [l:k, l:v] in items(a:spec.env)
            if type(l:k) != v:t_string || empty(l:k)
                return 'env: keys must be non-empty strings'
            endif
            if type(l:v) != v:t_string
                return 'env: values must be strings'
            endif
        endfor
    endif
    return ''
endfunction

function! s:ProjectBucket(st) abort
    let l:root = TaskManager_ProjectRoot()
    if !has_key(a:st.registry.project, l:root)
        let a:st.registry.project[l:root] = {}
    endif
    return a:st.registry.project[l:root]
endfunction

function! s:BuildEnv(extra) abort
    let l:env = exists('*environ') ? deepcopy(environ()) : {}
    for [l:k, l:v] in items(a:extra)
        let l:env[l:k] = l:v
    endfor
    return l:env
endfunction

function! s:NextRunId() abort
    let l:st = TaskManager_EnsureState()
    let l:id = get(l:st, 'next_run_id', 0) + 1
    let l:st.next_run_id = l:id
    return l:id
endfunction

function! s:RegisterDefaults() abort
    call TaskDefine('default', 'build', {'cmd': 'make'})
    call TaskDefine('default', 'clean', {'cmd': 'make clean'})
endfunction

function! TaskManager_NvimChunk(data, pending) abort
    let l:chunk = a:pending . join(a:data, "\n")
    let l:parts = split(l:chunk, "\n", 1)
    let l:pending = remove(l:parts, -1)
    return [l:pending, l:parts]
endfunction

function! s:PickerLinesFrom(tasks) abort
    let l:lines = []
    let l:idx = 1
    for l:task in a:tasks
        call add(l:lines, l:idx . '. ' . l:task.name . ' [' . l:task.scope . ']')
        let l:idx += 1
    endfor
    return l:lines
endfunction

function! s:SwitchQuickfix(qfid) abort
    let l:orig_id = get(getqflist({'id': 0}), 'id', 0)
    silent! execute 'colder ' . s:MAX_STACK_WALK
    let l:found = 0
    for l:step in range(0, s:MAX_WALK_STEPS - 1)
        let l:cur = get(getqflist({'id': 0}), 'id', 0)
        if l:cur == a:qfid
            let l:found = 1
            break
        endif
        silent! cnewer
        if get(getqflist({'id': 0}), 'id', 0) == l:cur
            break
        endif
    endfor
    if !l:found && l:orig_id > 0
        call s:SwitchQuickfixToOrig(l:orig_id)
    endif
    return l:found
endfunction

function! s:SwitchQuickfixToOrig(qfid) abort
    silent! execute 'colder ' . s:MAX_STACK_WALK
    for l:step in range(0, s:MAX_WALK_STEPS - 1)
        if get(getqflist({'id': 0}), 'id', 0) == a:qfid
            return 1
        endif
        let l:cur = get(getqflist({'id': 0}), 'id', 0)
        silent! cnewer
        if get(getqflist({'id': 0}), 'id', 0) == l:cur
            break
        endif
    endfor
    return 0
endfunction

function! s:CurrentActive() abort
    let l:st = TaskManager_EnsureState()
    return l:st.active
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Public functions
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! TaskManager_EnsureState() abort
    if !exists('g:taskmanager_state') || type(g:taskmanager_state) != v:t_dict
        let g:taskmanager_state = {'registry': {'default': {}, 'user': {}, 'project': {}}, 'active': {}, 'last': {}}
    endif
    let l:st = g:taskmanager_state
    for l:key in ['registry', 'active', 'last']
        if !has_key(l:st, l:key) || type(l:st[l:key]) != v:t_dict
            let l:st[l:key] = {}
        endif
    endfor
    for l:scope in s:SCOPES
        if !has_key(l:st.registry, l:scope) || type(l:st.registry[l:scope]) != v:t_dict
            let l:st.registry[l:scope] = {}
        endif
    endfor
    return l:st
endfunction

function! TaskDefine(scope, name, spec) abort
    let l:st = TaskManager_EnsureState()
    if type(a:scope) != v:t_string || index(s:SCOPES, a:scope) < 0
        call s:Error("invalid scope '" . string(a:scope) . "' (use default, user or project)")
        return 0
    endif
    if type(a:name) != v:t_string || a:name !~# s:VALID_NAME_PATTERN
        call s:Error("invalid task name '" . string(a:name) . "'")
        return 0
    endif
    let l:err = s:ValidateSpec(a:spec)
    if !empty(l:err)
        call s:Error(l:err)
        return 0
    endif
    if a:scope ==# 'project'
        let l:bucket = s:ProjectBucket(l:st)
        let l:bucket[a:name] = deepcopy(a:spec)
    else
        let l:st.registry[a:scope][a:name] = deepcopy(a:spec)
    endif
    return 1
endfunction

function! TaskManager_BeginProjectLoad(root) abort
    if type(a:root) != v:t_string || empty(a:root)
        return 0
    endif
    let l:st = TaskManager_EnsureState()
    let l:root = s:NormalizePath(a:root)
    let l:st.registry.project[l:root] = {}
    return 1
endfunction

function! TaskManager_ProjectRoot() abort
    let l:path = get(g:, 'IDE_ENV_PROJ_DATA_PATH', '')
    if type(l:path) == v:t_string && !empty(l:path) && l:path !=# '.' && l:path !=# './' && isdirectory(l:path)
        let l:abs = s:NormalizePath(l:path)
        if fnamemodify(l:abs, ':t') ==# '.vimproject'
            return s:NormalizePath(fnamemodify(l:abs, ':h'))
        endif
        return l:abs
    endif
    let l:markers = get(g:, 'projectmanager_project_markers', s:PROJECT_MARKERS)
    let l:start = s:NormalizePath(getcwd())
    for l:marker in l:markers
        let l:dir = l:start
        while 1
            let l:candidate = l:dir . '/' . l:marker
            if isdirectory(l:candidate) || filereadable(l:candidate)
                return l:dir
            endif
            let l:parent = fnamemodify(l:dir, ':h')
            if l:parent ==# l:dir || empty(l:parent)
                break
            endif
            let l:dir = l:parent
        endwhile
    endfor
    return l:start
endfunction

function! TaskManager_ResolveCwd(spec) abort
    let l:cwd = get(a:spec, 'cwd', '')
    if type(l:cwd) != v:t_string || empty(l:cwd)
        return TaskManager_ProjectRoot()
    endif
    if l:cwd =~# '^/'
        return s:NormalizePath(l:cwd)
    endif
    return s:NormalizePath(TaskManager_ProjectRoot() . '/' . l:cwd)
endfunction

function! TaskManager_Resolve(name) abort
    let l:st = TaskManager_EnsureState()
    if type(a:name) != v:t_string || empty(a:name)
        return {}
    endif
    let l:layers = {
        \ 'default': l:st.registry.default,
        \ 'user': l:st.registry.user,
        \ 'project': get(l:st.registry.project, TaskManager_ProjectRoot(), {}),
        \ }
    let l:present = {}
    for l:scope in s:SCOPES
        let l:present[l:scope] = has_key(l:layers[l:scope], a:name)
    endfor
    if !l:present.default && !l:present.user && !l:present.project
        return {}
    endif
    let l:merged = {}
    let l:effective = ''
    let l:overridden = []
    for l:scope in s:SCOPES
        if !l:present[l:scope]
            continue
        endif
        if !empty(l:effective)
            call add(l:overridden, l:effective)
        endif
        let l:effective = l:scope
        for [l:k, l:v] in items(l:layers[l:scope][a:name])
            if l:k ==# 'env'
                if !has_key(l:merged, 'env')
                    let l:merged.env = {}
                endif
                call extend(l:merged.env, deepcopy(l:v))
            else
                let l:merged[l:k] = deepcopy(l:v)
            endif
        endfor
    endfor
    return {'name': a:name, 'scope': l:effective, 'spec': l:merged, 'overridden': l:overridden}
endfunction

function! TaskManager_TaskNames() abort
    let l:st = TaskManager_EnsureState()
    let l:names = {}
    for l:name in keys(l:st.registry.default)
        let l:names[l:name] = 1
    endfor
    for l:name in keys(l:st.registry.user)
        let l:names[l:name] = 1
    endfor
    for l:name in keys(get(l:st.registry.project, TaskManager_ProjectRoot(), {}))
        let l:names[l:name] = 1
    endfor
    return sort(keys(l:names))
endfunction

function! TaskManager_List() abort
    let l:result = []
    for l:name in TaskManager_TaskNames()
        call add(l:result, TaskManager_Resolve(l:name))
    endfor
    return l:result
endfunction

function! TaskManager_ListRows() abort
    let l:rows = ['# name' . "\t" . 'scope' . "\t" . 'cmd' . "\t" . 'overridden']
    for l:task in TaskManager_List()
        let l:cmd = get(l:task.spec, 'cmd', '')
        if type(l:cmd) == v:t_list
            let l:cmd_disp = join(l:cmd, ' ')
        else
            let l:cmd_disp = l:cmd
        endif
        if empty(l:cmd_disp)
            let l:cmd_disp = s:MISSING_CMD
        endif
        let l:overridden = empty(l:task.overridden) ? '-' : join(l:task.overridden, ',')
        call add(l:rows, join([l:task.name, l:task.scope, l:cmd_disp, l:overridden], "\t"))
    endfor
    return l:rows
endfunction

function! TaskManager_PickerLines() abort
    return s:PickerLinesFrom(TaskManager_List())
endfunction

function! TaskManager_Complete(lead, cmdline, cursorpos) abort
    let l:result = []
    for l:name in TaskManager_TaskNames()
        if stridx(l:name, a:lead) == 0
            call add(l:result, l:name)
        endif
    endfor
    return l:result
endfunction

function! TaskManager_BuildArgv(cmd) abort
    if type(a:cmd) == v:t_list
        return copy(a:cmd)
    endif
    return [&shell] + split(&shellcmdflag) + [a:cmd]
endfunction

function! TaskManager_ParseOutput(lines, efm, cwd) abort
    let l:before_bufs = {}
    for l:b in getbufinfo()
        let l:before_bufs[l:b.bufnr] = 1
    endfor
    let l:raw = getqflist({'lines': a:lines, 'efm': a:efm})
    let l:raw_items = get(l:raw, 'items', [])
    let l:cwd = s:NormalizePath(a:cwd)
    let l:items = []
    let l:created_bufs = []
    for l:raw_item in l:raw_items
        let l:item = {}
        for l:key in ['lnum', 'end_lnum', 'col', 'end_col', 'vcol', 'nr', 'module', 'pattern', 'text', 'type', 'valid', 'user_data']
            if has_key(l:raw_item, l:key)
                let l:item[l:key] = l:raw_item[l:key]
            endif
        endfor
        let l:name = ''
        let l:raw_buf = get(l:raw_item, 'bufnr', 0)
        if l:raw_buf > 0 && bufexists(l:raw_buf)
            let l:name = bufname(l:raw_buf)
            if !has_key(l:before_bufs, l:raw_buf)
                call add(l:created_bufs, l:raw_buf)
            endif
        elseif has_key(l:raw_item, 'filename')
            let l:name = l:raw_item.filename
        endif
        if !empty(l:name)
            if l:name !~# '^/'
                let l:name = l:cwd . '/' . l:name
            endif
            let l:item.filename = s:NormalizePath(l:name)
        endif
        call add(l:items, l:item)
    endfor
    for l:buf in l:created_bufs
        if bufexists(l:buf) && l:buf != bufnr('%')
            silent! execute 'bwipeout! ' . l:buf
        endif
    endfor
    return l:items
endfunction

function! TaskManager_ActiveName() abort
    let l:active = s:CurrentActive()
    return empty(l:active) ? '' : get(l:active, 'name', '')
endfunction

function! TaskManager_Run(name) abort
    let l:st = TaskManager_EnsureState()
    if type(a:name) != v:t_string || empty(a:name)
        call s:Error("unknown task ''")
        return 0
    endif
    let l:resolved = TaskManager_Resolve(a:name)
    if empty(l:resolved)
        call s:Error("unknown task '" . a:name . "'")
        return 0
    endif
    if !has_key(l:resolved.spec, 'cmd') || empty(l:resolved.spec.cmd)
        call s:Error("task '" . a:name . "' has no cmd")
        return 0
    endif
    if !empty(l:st.active)
        call s:Error("task '" . l:st.active.name . "' is already running (use :TaskStop)")
        return 0
    endif
    let l:cwd = TaskManager_ResolveCwd(l:resolved.spec)
    if !isdirectory(l:cwd)
        call s:Error("task '" . a:name . "' failed to start: directory not found: " . l:cwd)
        return 0
    endif
    let l:argv = TaskManager_BuildArgv(l:resolved.spec.cmd)
    let l:env = s:BuildEnv(get(l:resolved.spec, 'env', {}))
    let l:mode = get(l:resolved.spec, 'mode', 'quickfix')
    let l:active = {
        \ 'run_id': s:NextRunId(),
        \ 'name': a:name,
        \ 'handle': 0,
        \ 'channel': 0,
        \ 'mode': l:mode,
        \ 'start': reltime(),
        \ 'lines': [],
        \ 'pending_out': '',
        \ 'pending_err': '',
        \ 'exit_status': s:STOPPED_SENTINEL,
        \ 'out_closed': l:mode ==# 'terminal' ? 1 : 0,
        \ 'bufnr': -1,
        \ 'stopping': 0,
        \ 'cwd': l:cwd,
        \ 'efm': get(l:resolved.spec, 'errorformat', ''),
        \ }
    try
        if has('nvim')
            let l:ok = s:RunNvim(l:active, l:argv, l:env)
        else
            let l:ok = s:RunVim(l:active, l:argv, l:env)
        endif
    catch
        call s:Error("task '" . a:name . "' failed to start: " . v:exception)
        return 0
    endtry
    if !l:ok
        return 0
    endif
    let l:st.active = l:active
    if l:mode ==# 'quickfix'
        echomsg "Task '" . a:name . "' started..."
    endif
    return 1
endfunction

function! s:RunVim(active, argv, env) abort
    let l:run_id = a:active.run_id
    if a:active.mode ==# 'terminal'
        let l:opts = {
            \ 'cwd': a:active.cwd,
            \ 'env': a:env,
            \ 'term_rows': s:TERMINAL_HEIGHT,
            \ 'term_finish': 'noclose',
            \ 'exit_cb': function('TaskManager_OnVimExit', [l:run_id]),
            \ }
        let l:save_splitbelow = &splitbelow
        set splitbelow
        try
            let l:buf = term_start(a:argv, l:opts)
        finally
            let &splitbelow = l:save_splitbelow
        endtry
        if l:buf <= 0
            call s:Error("task '" . a:active.name . "' failed to start: terminal window failed")
            return 0
        endif
        let a:active.bufnr = l:buf
        let a:active.handle = term_getjob(l:buf)
        let a:active.channel = 0
        return 1
    endif
    let l:opts = {
        \ 'cwd': a:active.cwd,
        \ 'env': a:env,
        \ 'out_mode': 'nl',
        \ 'err_mode': 'nl',
        \ 'out_cb': function('TaskManager_OnVimOut', [l:run_id]),
        \ 'err_cb': function('TaskManager_OnVimErr', [l:run_id]),
        \ 'exit_cb': function('TaskManager_OnVimExit', [l:run_id]),
        \ 'close_cb': function('TaskManager_OnVimClose', [l:run_id]),
        \ }
    let l:job = job_start(a:argv, l:opts)
    if type(l:job) != v:t_job || job_status(l:job) ==# 'fail'
        call s:Error("task '" . a:active.name . "' failed to start")
        return 0
    endif
    let a:active.handle = l:job
    let a:active.channel = job_getchannel(l:job)
    return 1
endfunction

function! s:RunNvim(active, argv, env) abort
    let l:run_id = a:active.run_id
    let l:opts = {
        \ 'cwd': a:active.cwd,
        \ 'env': a:env,
        \ 'on_exit': function('TaskManager_OnNvimExit', [l:run_id]),
        \ }
    if a:active.mode ==# 'terminal'
        let l:opts['term'] = v:true
        botright new
        execute 'resize ' . s:TERMINAL_HEIGHT
        try
            let l:id = jobstart(a:argv, l:opts)
        catch
            close!
            throw v:exception
        endtry
        if l:id <= 0
            close!
            call s:Error("task '" . a:active.name . "' failed to start")
            return 0
        endif
        let a:active.handle = l:id
        let a:active.channel = l:id
        let a:active.bufnr = bufnr('%')
        return 1
    endif
    let l:opts['on_stdout'] = function('TaskManager_OnNvimOut', [l:run_id])
    let l:opts['on_stderr'] = function('TaskManager_OnNvimErr', [l:run_id])
    let l:id = jobstart(a:argv, l:opts)
    if l:id <= 0
        call s:Error("task '" . a:active.name . "' failed to start")
        return 0
    endif
    let a:active.handle = l:id
    let a:active.channel = l:id
    return 1
endfunction

""""    Job callbacks (global so they survive :Reload)

function! s:VimAppendLine(msg) abort
    let l:active = s:CurrentActive()
    if empty(l:active)
        return
    endif
    for l:line in split(a:msg, "\n", 1)
        call add(l:active.lines, substitute(l:line, '\r$', '', ''))
    endfor
endfunction

function! TaskManager_OnVimOut(run_id, channel, msg) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    call s:VimAppendLine(a:msg)
endfunction

function! TaskManager_OnVimErr(run_id, channel, msg) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    call s:VimAppendLine(a:msg)
endfunction

function! TaskManager_OnVimExit(run_id, job, status) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let l:st.active.exit_status = a:status
    call s:MaybeFinalizeVim(a:run_id)
endfunction

function! TaskManager_OnVimClose(run_id, channel) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let l:st.active.out_closed = 1
    call s:MaybeFinalizeVim(a:run_id)
endfunction

function! s:MaybeFinalizeVim(run_id) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    if l:st.active.exit_status != s:STOPPED_SENTINEL && l:st.active.out_closed
        call s:FinalizeActive(a:run_id)
    endif
endfunction

function! TaskManager_OnNvimOut(run_id, job_id, data, event) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let [l:pending, l:lines] = TaskManager_NvimChunk(a:data, l:st.active.pending_out)
    let l:st.active.pending_out = l:pending
    call extend(l:st.active.lines, l:lines)
endfunction

function! TaskManager_OnNvimErr(run_id, job_id, data, event) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let [l:pending, l:lines] = TaskManager_NvimChunk(a:data, l:st.active.pending_err)
    let l:st.active.pending_err = l:pending
    call extend(l:st.active.lines, l:lines)
endfunction

function! TaskManager_OnNvimExit(run_id, job_id, status, event) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let l:st.active.exit_status = a:status
    if l:st.active.mode ==# 'terminal'
        let l:st.active.out_closed = 1
        call s:FinalizeActive(a:run_id)
    else
        call timer_start(0, function('TaskManager_OnNvimDeferred', [a:run_id]))
    endif
endfunction

function! TaskManager_OnNvimDeferred(run_id, timer) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    if l:st.active.exit_status != s:STOPPED_SENTINEL
        call s:FinalizeActive(a:run_id)
    endif
endfunction

function! s:FinalizeActive(run_id) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active) || l:st.active.run_id != a:run_id
        return
    endif
    let l:active = l:st.active
    let l:secs = printf('%.2f', reltimefloat(reltime(l:active.start)))
    if l:active.mode ==# 'quickfix'
        if l:active.stopping
            let l:st.active = {}
            echomsg "Task '" . l:active.name . "' stopped"
            return
        endif
        if !empty(l:active.pending_out)
            call add(l:active.lines, l:active.pending_out)
        endif
        if !empty(l:active.pending_err)
            call add(l:active.lines, l:active.pending_err)
        endif
        let l:efm = empty(l:active.efm) ? &errorformat : l:active.efm
        let l:items = TaskManager_ParseOutput(l:active.lines, l:efm, l:active.cwd)
        call setqflist([], ' ', {'title': 'Task: ' . l:active.name, 'items': l:items})
        let l:qfid = get(getqflist({'id': 0}), 'id', 0)
        let l:st.last = {'name': l:active.name, 'mode': 'quickfix', 'qfid': l:qfid}
        let l:st.active = {}
        if l:active.exit_status == 0
            echomsg "Task '" . l:active.name . "' passed (" . l:secs . "s)"
        else
            echomsg "Task '" . l:active.name . "' failed (exit " . l:active.exit_status . ", " . l:secs . "s)"
            execute 'botright copen ' . s:QUICKFIX_HEIGHT
        endif
    else
        let l:st.last = {'name': l:active.name, 'mode': 'terminal', 'bufnr': l:active.bufnr}
        let l:st.active = {}
        if l:active.stopping
            echomsg "Task '" . l:active.name . "' stopped"
        else
            echomsg "Task '" . l:active.name . "' finished (exit " . l:active.exit_status . ", " . l:secs . "s)"
        endif
    endif
    redraw
endfunction

function! TaskManager_Stop(force) abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.active)
        call s:Error('no task is running')
        return 0
    endif
    let l:active = l:st.active
    let l:name = l:active.name
    if a:force
        try
            if has('nvim')
                if l:active.handle > 0
                    let l:pid = 0
                    try
                        let l:pid = jobpid(l:active.handle)
                    catch
                        let l:pid = 0
                    endtry
                    if l:pid > 0
                        call luaeval("(vim.uv or vim.loop).kill(_A, 'sigkill')", l:pid)
                    endif
                endif
            else
                if type(l:active.handle) == v:t_job && job_status(l:active.handle) ==# 'run'
                    call job_stop(l:active.handle, 'kill')
                endif
            endif
        catch
            call s:Error("failed to stop task '" . l:name . "'")
            return 0
        endtry
        let l:st.active = {}
        echomsg "Task '" . l:name . "' stopped"
        return 1
    endif
    let l:stopped = 0
    try
        if has('nvim')
            if l:active.handle > 0
                let l:stopped = jobstop(l:active.handle) ? 1 : 0
            endif
        else
            if type(l:active.handle) == v:t_job && job_status(l:active.handle) ==# 'run'
                let l:stopped = job_stop(l:active.handle, 'term') ? 1 : 0
            endif
        endif
    catch
        let l:stopped = 0
    endtry
    if !l:stopped
        call s:Error("failed to stop task '" . l:name . "'")
        return 0
    endif
    let l:active.stopping = 1
    echomsg "Stopping task '" . l:name . "'"
    return 1
endfunction

function! TaskManager_RunFromList() abort
    let l:line = getline('.')
    if empty(l:line) || l:line[0] ==# '#'
        return 0
    endif
    let l:parts = split(l:line, "\t", 1)
    if empty(l:parts) || empty(l:parts[0])
        return 0
    endif
    let l:list_buf = bufnr('^' . escape(s:LIST_BUFFER_NAME, '/') . '$')
    if l:list_buf > 0 && bufnr('%') == l:list_buf && winnr('$') > 1
        silent! close
    endif
    return TaskManager_Run(l:parts[0])
endfunction

function! TaskManager_ListTasks() abort
    let l:rows = TaskManager_ListRows()
    let l:bufnr = bufnr('^' . escape(s:LIST_BUFFER_NAME, '/') . '$')
    if l:bufnr < 0
        botright new
        execute 'silent file ' . fnameescape(s:LIST_BUFFER_NAME)
        let l:bufnr = bufnr('%')
    else
        let l:win = bufwinnr(l:bufnr)
        if l:win > 0
            execute l:win . 'wincmd w'
        else
            botright split
            execute 'buffer ' . l:bufnr
        endif
    endif
    call setbufvar(l:bufnr, '&buftype', 'nofile')
    call setbufvar(l:bufnr, '&bufhidden', 'hide')
    call setbufvar(l:bufnr, '&swapfile', 0)
    call setbufvar(l:bufnr, '&buflisted', 0)
    call setbufvar(l:bufnr, '&modifiable', 1)
    silent! %delete _
    call setline(1, l:rows)
    call setbufvar(l:bufnr, '&modifiable', 0)
    nnoremap <buffer> <silent> <CR> :call TaskManager_RunFromList()<CR>
    execute 'resize ' . s:LIST_HEIGHT
    return 1
endfunction

function! s:QuickfixIdExists(qfid) abort
    if a:qfid <= 0
        return 0
    endif
    let l:info = getqflist({'id': a:qfid, 'size': 1})
    return !empty(l:info) && get(l:info, 'id', 0) == a:qfid
endfunction

function! TaskManager_OpenOutput() abort
    let l:st = TaskManager_EnsureState()
    if empty(l:st.last)
        call s:Error('no task output to show')
        return 0
    endif
    if get(l:st.last, 'mode', '') ==# 'quickfix'
        let l:qfid = get(l:st.last, 'qfid', 0)
        if l:qfid <= 0 || !s:QuickfixIdExists(l:qfid)
            call s:Error('no task output to show')
            return 0
        endif
        if !s:SwitchQuickfix(l:qfid)
            call s:Error('no task output to show')
            return 0
        endif
        execute 'botright copen ' . s:QUICKFIX_HEIGHT
        return 1
    endif
    let l:bufnr = get(l:st.last, 'bufnr', -1)
    if l:bufnr <= 0 || !bufexists(l:bufnr) || !bufloaded(l:bufnr)
        call s:Error('no task output to show')
        return 0
    endif
    let l:win = bufwinnr(l:bufnr)
    if l:win > 0
        execute l:win . 'wincmd w'
    else
        execute 'sbuffer ' . l:bufnr
    endif
    return 1
endfunction

function! TaskManager_Reset() abort
    let l:st = TaskManager_EnsureState()
    if !empty(l:st.active)
        return 0
    endif
    unlet! g:taskmanager_state
    call TaskManager_EnsureState()
    call s:RegisterDefaults()
    return 1
endfunction

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Commands
""""""""""""""""""""""""""""""""""""""""""""""""""""""

function! s:RunCommand(name) abort
    if !empty(a:name)
        call TaskManager_Run(a:name)
        return
    endif
    let l:tasks = TaskManager_List()
    if empty(l:tasks)
        call s:Error('no tasks defined')
        return
    endif
    let l:lines = s:PickerLinesFrom(l:tasks)
    let l:choice = inputlist(l:lines)
    if l:choice <= 0 || l:choice > len(l:tasks)
        return
    endif
    call TaskManager_Run(l:tasks[l:choice - 1].name)
endfunction

command! -nargs=? -complete=customlist,TaskManager_Complete TaskRun call s:RunCommand(<q-args>)
command! TaskList call TaskManager_ListTasks()
command! -bang TaskStop call TaskManager_Stop(<bang>0)
command! TaskOutput call TaskManager_OpenOutput()

""""""""""""""""""""""""""""""""""""""""""""""""""""""
""""    Init
""""""""""""""""""""""""""""""""""""""""""""""""""""""

call TaskManager_EnsureState()
call s:RegisterDefaults()

let s:user_config_path = get(g:, 'IDE_ENV_CONFIG_PATH', expand('~/.vim')) . '/' . s:USER_CONFIG_NAME
if filereadable(s:user_config_path)
    execute 'silent! source ' . fnameescape(s:user_config_path)
endif

let &cpoptions = s:save_cpo
