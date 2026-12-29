" Session Function
" ===========================================
" Cross session operation, or session related operation
" -------------------------------------------
"  Session Load/Open
" -------------------------------------------
function! SessionGetPath(...)
    let session_path=""
    if a:0 == 1
        if a:1 == 'autosave' || a:1 == 'as'
            let session_path=g:IDE_ENV_SESSION_AUTOSAVE_PATH
        elseif a:1 == 'default' || a:1 == 'def'
            let session_path=g:IDE_ENV_SESSION_PATH
        else
            let session_path=a:1
        endif
    else
        let session_path=g:IDE_ENV_SESSION_PATH
    endif
    return session_path
endfunction

command! -nargs=*  SessionFile call SessionFile(<f-args>)
function! SessionFile(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    if empty(glob(session_path))
        call system('mkdir ' . session_path)
    endif

    " Session path
    let session_file=session_path."/session.vim"

    exec "tabnew ". session_file
endfunction

function! s:SessionRoot(session_path)
    let l:path = substitute(fnamemodify(a:session_path, ':p'), '/\+$', '', '')
    let l:proj_dir = fnamemodify(l:path, ':h')
    if fnamemodify(l:proj_dir, ':t') ==# '.vimproject'
        return fnamemodify(l:proj_dir, ':h')
    endif
    return ''
endfunction

function! s:SessionRelPath(root, path)
    if empty(a:root)
        return a:path
    endif
    let l:prefix = substitute(a:root, '/\+$', '', '') . '/'
    if stridx(a:path, l:prefix) == 0
        return a:path[len(l:prefix):]
    endif
    return a:path
endfunction

function! SessionResolvePath(path)
    let l:root = get(g:, 'IDE_ENV_SESSION_LOAD_ROOT', '')
    if empty(l:root) || a:path[0] ==# '/'
        return a:path
    endif
    return l:root . '/' . a:path
endfunction

function! s:SessionBookmarkToRel(file, root)
    if empty(a:root) || !filereadable(a:file)
        return
    endif
    let l:prefix = substitute(a:root, '/\+$', '', '') . '/'
    let l:pattern = "\\V'" . escape(l:prefix, '\') . "\\m\\ze[^']*': \\["
    call writefile(map(readfile(a:file), {_, line -> substitute(line, l:pattern, "'", 'g')}), a:file)
endfunction

function! s:SessionBookmarkToAbs(file, root)
    if empty(a:root) || !filereadable(a:file)
        return a:file
    endif
    let l:tmp = tempname()
    let l:expr = '\=submatch(1)[0] ==# "/" ? submatch(1) : ' . string(a:root) . ' . "/" . submatch(1)'
    let l:lines = map(readfile(a:file), {_, line -> substitute(line, "'\\zs\\([^']*\\)\\ze': \\[", l:expr, 'g')})
    call writefile(l:lines, l:tmp)
    return l:tmp
endfunction

command! -nargs=*  SessionStore call SessionStore(<f-args>)
function! SessionStore(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    if empty(glob(session_path))
        call system('mkdir ' . session_path)
    endif

    let session_root = s:SessionRoot(session_path)

    " Session path
    let session_file=session_path."/session.vim"
    let session_bookmark_file=session_path."/bookmark.vim"
    let session_highlight=session_path."/highlight.hl"

    " Vars
    let current_buffer_name=expand('%:p')
    let buf_cnt=0
    let tab_cnt=0

    " Buf variable
    let bufcount = bufnr("$")
    if bufcount == 1
        echoe "Preventing writing only 1 page to session."
        return
    endif

    call writefile(['" Vim session file'], session_file, "")
    call writefile(['" Session open buffer'], session_file, "a")
    call writefile(['""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""'], session_file, "a")

    for each_buf in getbufinfo()
        " echom each_buf.name . '-' . each_buf.lnum
        if !empty(glob(each_buf.name)) && buflisted(each_buf.name) == 1
            let buf_rel = s:SessionRelPath(session_root, each_buf.name)
            let buf_cmd = "execute 'badd +". each_buf.lnum . " ' . fnameescape(SessionResolvePath(" . string(buf_rel) . "))"
            call writefile([buf_cmd], session_file, "a")
            let buf_cnt = buf_cnt + 1
        endif
    endfor

    " opened tab
    " FIXME, No win support.
    let tabcount = tabpagenr("$")
    let current_tab_idx = tabpagenr()

    let tabidx = 1
    call writefile(['" Session opened tab'], session_file, "a")
    call writefile(['""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""'], session_file, "a")
    while tabidx <= tabcount
        let tmp_buf_idx = tabpagebuflist(tabidx)[0]
        let currtabname = expand('#' . tmp_buf_idx . ':p')

        " echom 'Tab:'.currtabname.'-'.bufloaded(currtabname).'-'.bufexists(currtabname).'-'.buflisted(currtabname)
        if !empty(glob(currtabname)) && buflisted(currtabname) == 1
            " FIXME, do it on acturally tab.
            exec 'tabn '.tabidx
            " echo 'tabn '.tabidx
            let tab_rel = s:SessionRelPath(session_root, currtabname)
            let tab_cmd = "execute 'tabnew +". line('.') . " ' . fnameescape(SessionResolvePath(" . string(tab_rel) . "))"
            call writefile([tab_cmd], session_file, "a")
            if current_tab_idx == tabidx
                call writefile(["let session_previous_tabnr=tabpagenr('$')"], session_file, "a")
            endif

            let tab_cnt = tab_cnt + 1
        endif
        let tabidx = tabidx + 1
    endwhile
    exec 'tabn '.current_tab_idx

    call writefile(['" Restore settings'], session_file, "a")
    call writefile(['""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""""'], session_file, "a")
    call writefile(['"Open buffer:'. bufname("%")], session_file, "a")
    call writefile(["exe 'tabn ' . session_previous_tabnr" ], session_file, "a")

    " Save bookmark
    silent! exe "BookmarkSave " . session_bookmark_file
    call s:SessionBookmarkToRel(session_bookmark_file, session_root)
    silent! exe "HI save " . session_highlight
    echo 'Session Stored finished., Tab:' . tab_cnt . ', Buf:' . buf_cnt. ", File: ". session_path
endfunction

command! -nargs=*  SessionLoad call SessionLoad(<f-args>)
function! SessionLoad(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    " Session path
    let session_file=session_path."/session.vim"
    let session_bookmark_file=session_path."/bookmark.vim"
    let session_highlight=session_path."/highlight.hl"

    if empty(glob(session_path)) || !isdirectory(session_path)
        echom "Folder not found. Session: ". session_path
        return
    endif

    let current_buffer_name=expand('%:p')
    let bufcount = bufnr("$")

    let session_root = s:SessionRoot(session_path)
    let g:IDE_ENV_SESSION_LOAD_ROOT = session_root
    if !empty(glob(session_file))
        silent! exec 'source ' . session_file
        " exec 'source ' . session_file
    endif
    unlet! g:IDE_ENV_SESSION_LOAD_ROOT
    if current_buffer_name == "" &&  bufcount == 1
        tabc 1
    endif

    if !empty(glob(session_bookmark_file))
        let bookmark_tmp = s:SessionBookmarkToAbs(session_bookmark_file, session_root)
        silent! exec 'BookmarkLoad ' . bookmark_tmp
        if bookmark_tmp !=# session_bookmark_file
            call delete(bookmark_tmp)
        endif
    endif
    if !empty(glob(session_highlight))
        silent! exec 'HI load ' . session_highlight
    endif
    echo 'Session loaded. Tab:' . tabpagenr("$") . ', Buf:'.bufnr("$"). " Session:" . session_file
endfunction

"  Bookmark
" -------------------------------------------
command! -nargs=*  SessionStoreBookmark call SessionStoreBookmark(<f-args>)
function! SessionStoreBookmark(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    let session_bookmark_file=session_path."/bookmark.vim"

    if empty(glob(session_path))
        call system('mkdir ' . session_path)
    endif

    silent! exe "BookmarkSave " . session_bookmark_file
    call s:SessionBookmarkToRel(session_bookmark_file, s:SessionRoot(session_path))
    echo "Session bookmark stored. Session Bookmark:" . session_bookmark_file
endfunction

command! -nargs=*  SessionLoadBookmark call SessionLoadBookmark(<f-args>)
function! SessionLoadBookmark(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    let session_bookmark_file=session_path."/bookmark.vim"

    if !empty(glob(session_bookmark_file))
        let bookmark_tmp = s:SessionBookmarkToAbs(session_bookmark_file, s:SessionRoot(session_path))
        silent! exec 'BookmarkLoad ' . bookmark_tmp
        if bookmark_tmp !=# session_bookmark_file
            call delete(bookmark_tmp)
        endif
    endif
    echo "Session bookmark loaded. Session Bookmark:" . session_bookmark_file
endfunction

"  Highight
" -------------------------------------------
command! -nargs=*  SessionStoreHighlight call SessionStoreHighlight(<f-args>)
function! SessionStoreHighlight(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    let session_highlight=session_path."/highlight.hl"

    if empty(glob(session_path))
        call system('mkdir ' . session_path)
    endif

    silent! exe "HI save " . session_highlight
    echo "Session highlight stored. Session highlight:" . session_highlight
endfunction

command! -nargs=*  SessionLoadHighlight call SessionLoadHighlight(<f-args>)
function! SessionLoadHighlight(...)
    if a:0 == 1
        let session_path=SessionGetPath(a:1)
    elseif a:0 == 2
        let session_path=SessionGetPath(a:1, a:2)
    else
        let session_path=SessionGetPath()
    endif

    let session_highlight=session_path."/highlight.hl"

    if !empty(glob(session_highlight))
        silent! exec 'HI load ' . session_highlight
    endif
    echo "Session highlight loaded. Session highlight:" . session_highlight
endfunction

" -------------------------------------------
"  Session copy/paste op
" -------------------------------------------
function! SessionYank()
    new
    "v"                 for characterwise text
    "V"                 for linewise text
    "<CTRL-V>{width}"   for blockwise-visual text
    ""                  for an empty or unknown register
    " call setline(1,getregtype())
    let l:setline_msg=substitute(setline(1,getregtype()), '\n\+', '', '')
    " Put the text [from register x] after the cursor
    let l:yank_msg=substitute(execute('put'), '\n\+', '', '')

    silent! exec 'wq! ' . g:IDE_ENV_CLIP_PATH
    silent! exec 'bdelete ' . g:IDE_ENV_CLIP_PATH
    echo 'SessionYank, ' . l:yank_msg .", " . l:setline_msg
endfunction

function! SessionPaste(command)
    silent exec 'sview ' . g:IDE_ENV_CLIP_PATH
    let l:opt=getline(1)
    " let l:paste_msg=substitute(execute('2,$yank'), '\n\+', '', '')
    let l:paste_msg=substitute(execute('2,$yank'), '\n\+', '', '')
    let l:paste_msg=substitute(l:paste_msg, 'yanked', 'pasted', '')
    " 2,$yank
    if (l:opt == 'v')
        call setreg('"', strpart(@",0,strlen(@")-1), l:opt) " strip trailing endline ?
    else
        call setreg('"', @", l:opt)
    endif
    silent exec 'bdelete ' . g:IDE_ENV_CLIP_PATH
    silent exec 'normal ' . a:command
    " echo 'SessionPaste'
    echo 'SessionPaste, ' . l:paste_msg
endfunction
" -------------------------------------------
"  Clip op
" -------------------------------------------
command! ClipRead call ClipRead()

function! ClipRead()
    " let @c = system('cat ' . g:IDE_ENV_CLIP_PATH)
    " echo 'Read '.@c.'to reg c'
    echo system('cat ' . g:IDE_ENV_CLIP_PATH . '|tail -n 1 | tr -d "\n\r"')
endfunc

command! ClipOpen call ClipOpen()

function! ClipOpen()
    let l:clip_buf = system('cat ' . g:IDE_ENV_CLIP_PATH . '|tail -n 1 | tr -d "\n\r"')
    if !empty(glob(l:clip_buf))
        execute 'tabnew ' . l:clip_buf
    else
        " echo 'File not found'
        echo 'File not found. "' . l:clip_buf . '"'
    endif
endfunc

command! ClipStore call ClipStore()
function! ClipStore()
    echo system('echo ' . expand('%:p') . ' > ' . g:IDE_ENV_CLIP_PATH)
endfunc

command! ClipFile call ClipFile()
function! ClipFile()
    if !empty(glob(g:IDE_ENV_CLIP_PATH))
        execute 'tabnew ' . g:IDE_ENV_CLIP_PATH
    endif
endfunc

" -------------------------------------------
"  Title
" -------------------------------------------
command! -nargs=? Title :call <SID>Title(<q-args>)
function! s:Title(title_name)
    let g:IDE_ENV_IDE_TITLE=a:title_name
    if version >= 802
        redrawtabline
    else
        " old version didn't have redrawtabline
        " so use redraw all for it
        redraw!
    endif
endfunc

" -------------------------------------------
"  Buffer
" -------------------------------------------
command! BufReload call BufReload()
function! BufReload()
    " Reload each buffer
    for each_buf in getbufinfo()
        " echom each_buf.name . '-' . each_buf.lnum
        if !empty(glob(each_buf.name)) && buflisted(each_buf.name) == 1
            :edit!
        endif
    endfor

    " Update each tab
    let tabcount = tabpagenr("$")
    let current_tab_idx = tabpagenr()

    let tabidx = 1
    while tabidx <= tabcount
        let tmp_buf_idx = tabpagebuflist(tabidx)[0]
        let currtabname = expand('#' . tmp_buf_idx . ':p')

        if !empty(glob(currtabname)) && buflisted(currtabname) == 1
            " FIXME, do it on acturally tab.
            silent! exec 'tabn '.tabidx
            silent! exec 'edit! '
        endif
        let tabidx = tabidx + 1
    endwhile
    exec 'tabn '.current_tab_idx

endfunc
