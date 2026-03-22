package main

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/linux"
import px "core:sys/posix"
import "core:terminal/ansi"

Cmd :: enum {
    None,
    // steps to next tkn
    NextStep,
    // steps to next breakpoint
    NextBreak,
    // steps to the end of the current loop
    NextLoop,
    // quits out of repl
    Quit,
    // outputs available commands and their usage
    Help,

    // scrolls the page down
    Down,
    // scrolls the page up
    Up,
    // scrolls the page right
    Right,
    // scrolls the page left
    Left,

    // swap code and output
    Display,
    // reload
    Reload,
}

Next :: enum {
    Step, Break, BreakContinue, Loop
}

InterpretCallback :: enum {
    None,
    InputRequired, 
    InterpretCountMaxReached, 
    NotInLoop, 
    ProgramFinished
}

Msg :: enum {
    None,
    Help,
    InvalidCmd,
    NotInLoop,
    CmdBufMax,
    ReadInput,
    InterpretCountMaxReached,
    MachineBroken,
}

DisplayMode :: enum {
    Code, Output
}

msg_to_string :: proc(msg: Msg) -> (output: string) {
    switch msg {
    case .Help: output =
`next <step|break|loop>    = steps through the program
quit                      = exits out of the repl
help                      = outputs commands and usage
move <left|up|right|down> = navigate through code
display                   = swaps display mode between code and output`
    case .InvalidCmd: output = "Invalid command.  Try `help` to see valid commands"
    case .NotInLoop: output = "Not currently in a loop"
    case .CmdBufMax: output = "Reached Max Capacity of Command Buffer"
    case .ReadInput: output = "Program requires input"
    case .InterpretCountMaxReached: output = "Possible Infinite Loop detected"
    case .MachineBroken: output = "Cannot continue interpreting.  Machine has broken."
    case .None:
    case: 
    }

    return
}

repl_loop :: proc(src: string, tkns: []Atom) {
    code_row_offset, code_col_offset: int
    out_row_offset, out_col_offset: int

    curr_tkn_idx := 0
    msg : Msg = Msg.Help
    machine_broken := false
    display_mode := DisplayMode.Code
    output := strings.builder_make()

    loops : [dynamic]int
    defer delete(loops)

    tape : [65536]byte
    ptr  : int = 0

    termios: px.termios
    
    if px.tcgetattr(px.STDIN_FILENO, &termios) == px.result.FAIL {
        fmt.println("failed to get terminal attributes")
        return
    }

    orig := termios

    set_raw_mode(&termios)

    defer px.tcsetattr(
        px.STDIN_FILENO, 
        px.TC_Optional_Action.TCSANOW, 
        &orig
    )

    MAX_LENGTH :: 10

    buf: [MAX_LENGTH]byte
    cmd_buffer_builder := strings.builder_from_bytes(buf[:])
    cmd_cursor := 0
    for {
        ws := get_win_size()
        rows := int(ws.rows)
        cols := int(ws.cols)

        print_repl(
            tkns, src, strings.to_string(output), display_mode,
            rows, cols, 
            &tape, ptr,
            code_row_offset, code_col_offset, 
            out_row_offset, out_col_offset,
            curr_tkn_idx, loops[:], 
            strings.to_string(cmd_buffer_builder), 
            cmd_cursor, 
            msg
        )

        buf : [1]byte
        bytes_read, err := os.read(os.stdin, buf[:])
        if err != nil {
            fmt.println("Error reading byte:", err)
            return
        }
        if bytes_read == 0 {
            fmt.println("Reached EOF")
            return
        }

        char := rune(buf[0])
        switch char {
            case 'a'..='z', 'A'..='Z', '0'..='9', ' ':
                if strings.builder_len(cmd_buffer_builder) == MAX_LENGTH {
                    msg = Msg.CmdBufMax
                    continue;
                }

                msg = nil
                offset, err := strings.write_rune(&cmd_buffer_builder, char)
                if err != nil {
                    fmt.eprintln("Error when appending rune", char, "to cmd buffer")
                    return
                }
                cmd_cursor += offset
            case BACKSPACE, DEL:
                msg = nil
                _, offset := strings.pop_rune(&cmd_buffer_builder)
                cmd_cursor -= offset
            case NEWLINE, RET:
                cmd := strings.clone(strings.to_string(cmd_buffer_builder))
                
                new_msg, quit := handle_cmd(
                    src, machine_broken, &display_mode, cmd, 
                    rows, cols, 
                    &code_row_offset, &code_col_offset, 
                    &out_row_offset, &out_col_offset, 
                    tkns, &curr_tkn_idx, 
                    &tape, &ptr, 
                    &loops, 
                    &output
                )

                if quit {
                    return
                }

                msg = new_msg

                if msg == Msg.InterpretCountMaxReached {
                    machine_broken = true
                }

                strings.builder_reset(&cmd_buffer_builder)
                cmd_cursor = 0
        }
    }
}

set_raw_mode :: proc(termios: ^px.termios) {
    termios.c_lflag -= {
        px.CLocal_Flag_Bits.ECHO, 
        px.CLocal_Flag_Bits.ICANON,
        px.CLocal_Flag_Bits.ISIG,
        px.CLocal_Flag_Bits.IEXTEN
    }

    termios.c_iflag -= {
        px.CInput_Flag_Bits.IXON,
        px.CInput_Flag_Bits.INLCR,
        px.CInput_Flag_Bits.ICRNL,
        px.CInput_Flag_Bits.IGNCR,
    }

    termios.c_oflag -= {
        px.COutput_Flag_Bits.OPOST
    }

    termios.c_cc[px.Control_Char.VMIN] = 1
    termios.c_cc[px.Control_Char.VTIME] = 0

    if px.tcsetattr(
        px.STDIN_FILENO, 
        px.TC_Optional_Action.TCSANOW, 
        termios
    ) == px.result.FAIL {
        fmt.println("failed to set terminal attributes")
        return
    }
}

handle_cmd :: proc(
    src: string, machine_broken: bool, display_mode: ^DisplayMode,
    cmd: string, 
    rows, cols: int,
    code_row_offset, code_col_offset: ^int,
    out_row_offset, out_col_offset: ^int,
    tkns: []Atom, curr_tkn_idx: ^int,
    tape: ^[65536]byte, ptr: ^int,
    loops: ^[dynamic]int,
    output: ^strings.Builder
) -> (msg: Msg = .None, should_quit: bool) {
    cmd := parse_cmd(cmd)
    orig_loop_depth := len(loops)

    switch cmd {
    case .None:
        msg = Msg.InvalidCmd
        return
    case .NextStep:
        if machine_broken {
            msg = Msg.MachineBroken
            return
        }

        cb := interpret(
            Next.Step, 
            tkns, curr_tkn_idx, 
            tape, ptr, 
            loops, orig_loop_depth,
            output
        )

        #partial switch cb {
        case InterpretCallback.InputRequired:
            print_repl(
                tkns, src, strings.to_string(output^), display_mode^,
                rows, cols,
                tape, ptr^,
                code_row_offset^, code_col_offset^, 
                out_row_offset^, out_col_offset^,
                curr_tkn_idx^, nil, 
                "", 0, 
                Msg.ReadInput
            )

            b := read_byte()
            tape[ptr^] = b
            curr_tkn_idx^ += 1
        case .ProgramFinished:
            return
        }

        return
    case .NextBreak:
        if machine_broken {
            msg = Msg.MachineBroken
            return
        }

        cb := interpret(
            Next.Break, 
            tkns, curr_tkn_idx, 
            tape, ptr, 
            loops, orig_loop_depth,
            output
        )

        for cb != nil {
            #partial switch cb {
            case .InputRequired:
                print_repl(
                    tkns, src, strings.to_string(output^), display_mode^,
                    rows, cols,
                    tape, ptr^,
                    code_row_offset^, code_col_offset^, 
                    out_row_offset^, out_col_offset^,
                    curr_tkn_idx^, nil, 
                    "", 0, 
                    Msg.ReadInput
                )

                b := read_byte()
                tape[ptr^] = b
                curr_tkn_idx^ += 1
            case .InterpretCountMaxReached:
                msg = Msg.InterpretCountMaxReached
                return
            case .ProgramFinished:
                return
            }

            cb = interpret(
                Next.BreakContinue, 
                tkns, curr_tkn_idx, 
                tape, ptr, 
                loops, orig_loop_depth,
                output
            )
        }
        return
    case .NextLoop:
        if machine_broken {
            msg = Msg.MachineBroken
            return
        }

        cb := interpret(
            Next.Loop, 
            tkns, curr_tkn_idx, 
            tape, ptr, 
            loops, orig_loop_depth,
            output
        )

        for cb != nil {
            switch cb {
            case .InputRequired:
                print_repl(
                    tkns, src, strings.to_string(output^), display_mode^,
                    rows, cols,
                    tape, ptr^,
                    code_row_offset^, code_col_offset^, 
                    out_row_offset^, out_col_offset^,
                    curr_tkn_idx^, nil, 
                    "", 0, 
                    Msg.ReadInput
                )

                b := read_byte()
                tape[ptr^] = b
                curr_tkn_idx^ += 1
            case .InterpretCountMaxReached:
                msg = Msg.InterpretCountMaxReached
                return
            case .NotInLoop:
                msg = Msg.NotInLoop
                return
            case .None:
                msg = Msg.None
                return
            case .ProgramFinished:
                return
            }

            cb = interpret(
                Next.Loop, 
                tkns, curr_tkn_idx, 
                tape, ptr, 
                loops, orig_loop_depth,
                output
            )
        }
        return
    case .Quit: 
        should_quit = true
        return
    case .Help: 
        msg = Msg.Help
        return
    case .Down: 
        offset : ^int
        length : int
        switch display_mode^ {
        case .Code:   
            offset = code_row_offset

            src_lines := strings.split_lines(src)
            defer delete(src_lines) 

            length = len(src_lines)
        case .Output: 
            offset = out_row_offset

            src_lines := strings.split_lines(strings.to_string(output^))
            defer delete(src_lines) 

            length = len(src_lines)
        }
        if offset^ + 1 >= length { return }
        offset^ += 1
    case .Up:
        offset : ^int
        switch display_mode^ {
        case .Code:   offset = code_row_offset
        case .Output: offset = out_row_offset
        }
        if offset^ == 0 { return }
        offset^ -= 1
    case .Right:
        offset : ^int
        lines : []string
        defer delete(lines)

        switch display_mode^ {
        case .Code:   
            offset = code_row_offset
            lines = strings.split_lines(src)
        case .Output: 
            offset = out_row_offset
            lines = strings.split_lines(strings.to_string(output^))
        }

        length : int
        for line in lines {
            length = max(length, len(line))
        }

        if offset^ + 1 >= length { return }
        offset^ += 1
    case .Left:
        offset : ^int
        switch display_mode^ {
        case .Code:   offset = code_row_offset
        case .Output: offset = out_row_offset
        }
        if offset^ == 0 { return }
        offset^ -= 1
    case .Display:
        switch display_mode^ {
        case .Code:   display_mode^ = .Output
        case .Output: display_mode^ = .Code
        }
        return
    case .Reload:
        tape^ = [65536]byte{}
        ptr^ = 0
        curr_tkn_idx^ = 0
        delete(loops^)
        loops^ = make([dynamic]int)
        strings.builder_reset(output)
    }

    return
}

parse_cmd :: proc(cmd: string) -> Cmd {
    switch cmd {
        case "next step",  "ns": return Cmd.NextStep
        case "next break", "nb": return Cmd.NextBreak
        case "next loop",  "nl": return Cmd.NextLoop
        case "up",         "u" : return Cmd.Up
        case "left",       "l" : return Cmd.Left
        case "right",      "r" : return Cmd.Right
        case "down",       "d" : return Cmd.Down
        case "help",       "h" : return Cmd.Help
        case "quit",       "q" : return Cmd.Quit
        case "display"         : return Cmd.Display
        case "reload"          : return Cmd.Reload
    }
    return nil
}

read_byte :: proc() -> byte {
    buf : [1]byte
    bytes_read, err := os.read(os.stdin, buf[:])
    if err != nil {
        panic(fmt.aprint("Error reading byte:", err))
    }
    if bytes_read == 0 {
        panic("Reached EOF")
    }
    return buf[0]
}

interpret :: proc(
    next: Next,
    tkns: []Atom, curr_tkn_idx: ^int,
    tape: ^[65536]byte, ptr: ^int, 
    loops: ^[dynamic]int, orig_loop_depth: int,
    output: ^strings.Builder
) -> (cb: InterpretCallback = .None) {
    INTERPRET_COUNT_MAX := 1_000_000
    interpret_count := 0
    
    switch next {
    case .Step: interpret_atom(tkns, curr_tkn_idx, tape, ptr, loops, output) or_return
    case .Break:
        interpret_atom(tkns, curr_tkn_idx, tape, ptr, loops, output) or_return
        fallthrough
    case .BreakContinue:
        for curr_tkn_idx^ >= len(tkns) ||
            tkns[curr_tkn_idx^].tkn != Tkn.Break 
        {
            if interpret_count >= INTERPRET_COUNT_MAX {
                return .InterpretCountMaxReached
            }
            interpret_atom(tkns, curr_tkn_idx, tape, ptr, loops, output) or_return
            interpret_count += 1
        }
    case .Loop:
        if len(loops) <= 0 {
            return .NotInLoop
        }
        
        for len(loops) >= orig_loop_depth {
            if interpret_count >= INTERPRET_COUNT_MAX {
                return .InterpretCountMaxReached
            }
            interpret_atom(tkns, curr_tkn_idx, tape, ptr, loops, output) or_return
            interpret_count += 1
        }
    }
    if curr_tkn_idx^ >= len(tkns) {
        cb = .ProgramFinished
    }
    return
}

interpret_atom :: proc(
    tkns: []Atom, curr_tkn_idx: ^int,
    tape: ^[65536]byte, ptr: ^int, 
    loops: ^[dynamic]int, output: ^strings.Builder
) -> (cb: InterpretCallback = .None) {
    if curr_tkn_idx^ >= len(tkns) {
        return
    }

    switch tkns[curr_tkn_idx^].tkn {
    case .Left:
        ptr^ -= 1
        ptr^ %%= 65536
        curr_tkn_idx^ += 1
    case .Right: 
        ptr^ += 1
        ptr^ %%= 65536
        curr_tkn_idx^ += 1
    case .Dec: 
        tape[ptr^] -= 1
        curr_tkn_idx^ += 1
    case .Inc: 
        tape[ptr^] += 1
        curr_tkn_idx^ += 1
    case .StartLoop: 
        if tape[ptr^] == 0 {
            if loops[len(loops) - 1] == curr_tkn_idx^ {
                pop(loops)
            }
            curr_tkn_idx^ += 1
            for loops_count := 0 ; 
                loops_count != 0 || tkns[curr_tkn_idx^].tkn != Tkn.EndLoop; 
                curr_tkn_idx^ += 1 
            { 
                if tkns[curr_tkn_idx^].tkn == Tkn.StartLoop {
                    loops_count += 1
                } else if tkns[curr_tkn_idx^].tkn == Tkn.EndLoop {
                    loops_count -= 1
                }
            }
        } else {
            if len(loops) <= 0 || loops[len(loops) - 1] != curr_tkn_idx^ {
                append(loops, curr_tkn_idx^)
            }
        }
        curr_tkn_idx^ += 1
    case .EndLoop: curr_tkn_idx^ = loops[len(loops) - 1]
    case .Read:
        cb = InterpretCallback.InputRequired
        return 
    case .Write: 
        strings.write_byte(output, tape[ptr^])
        curr_tkn_idx^ += 1 
    case .Break: curr_tkn_idx^ += 1
    }
    if curr_tkn_idx^ >= len(tkns) {
        cb = .ProgramFinished
    }
    return
}

WinSize :: struct {
    rows, cols: c.ushort,
    x_pxs, y_pxs: c.ushort, //unused
}

get_win_size :: proc() -> (ws: WinSize) {
    err := linux.ioctl(linux.STDOUT_FILENO, linux.TIOCGWINSZ, uintptr(&ws))
    if err != 0 {
        errno := px.get_errno()
        #partial switch errno {
        case .NONE:   fmt.println("no error exists.. you messed up")
        case .EBADF:  fmt.println("fd is not a valid file descriptor")
        case .EFAULT: fmt.println("argp references inaccessible memory")
        case .EINVAL: fmt.println("invalid op or argp")
        case .ENOTTY: fmt.println("invalid fd or operation on fd")
        case: fmt.println("unreachable")
        }
        panic("error with ioctl")
    }

    return
}

print_repl :: proc(
    tkns: []Atom, src: string, output: string,
    display_mode: DisplayMode,
    rows, cols: int, 
    tape: ^[65536]byte, ptr: int,
    row_offset, col_offset: int,
    out_row_offset, out_col_offset: int,
    curr_tkn_idx: int,
    looping_tkns: []int,
    cmd_buffer: string,
    cmd_cursor: int,
    msg: Msg,
) {
    fmt.print(ERASE_SCREEN, flush = false)

    fmt.print(ansi.CSI + ansi.CUP, flush = false)

    screen_width := cols - TOTAL_LINE_NUM_WIDTH
    screen_height := rows - INFO_HEIGHT

    print_tape(tape, ptr, cols)

    switch display_mode {
        case .Code: print_code(
            tkns, src, 
            row_offset, col_offset, 
            screen_width, screen_height, 
            curr_tkn_idx, looping_tkns
        )
        case .Output: print_output(
            output, 
            screen_width, screen_height,
            out_row_offset, out_col_offset, 
            rows, cols
        )
    }
    
    print_msg(cols, msg)

    print_cmd_buffer(cmd_buffer, cols)

    print_repl_info(tkns, row_offset, col_offset, cols, curr_tkn_idx)

    fix_cursor(cmd_cursor)

    fmt.print("", flush = true)
}

print_tape :: proc(tape: ^[65536]byte, ptr: int, cols: int) {
    TAPE_ELEMENT_LEN :: 4
    tape_slice_len := int(math.ceil(f32(cols) / f32(TAPE_ELEMENT_LEN) - 1.))
    tape_slice_width := tape_slice_len * TAPE_ELEMENT_LEN + 1
    tape_slice_left_pad := (cols - tape_slice_width) / 2
    leftmost_idx := ptr - tape_slice_len / 2

    fmt.print(TAPE_COLOR_BG, TAPE_COLOR_FG, sep = "", flush = false)
    for i := 0; i < tape_slice_left_pad; i += 1 {
        fmt.print(" ", flush = false)
    }
    for i := 0; i < tape_slice_len; i += 1 {
        idx := i + leftmost_idx
        switch idx {
        case 0..<10: 
            fmt.printf("  %i ", idx, flush = false)
        case -9..<0, 10..<100:
            fmt.printf(" %i ", idx, flush = false)
        case -99..<-9, 100..<1000: 
            fmt.printf(" %i", idx, flush = false)
        case -999..<-99, 1000..<10000: 
            fmt.printf("%i", idx, flush = false)
        case: 
            fmt.printf("..%-2i", idx %% 65536 % 100, flush = false)
        }
    }
    for i := tape_slice_left_pad + tape_slice_width; i <= cols; i += 1 {
        fmt.print(" ", flush = false)
    }
    fmt.print(ansi.CSI + ansi.CNL, flush = false)

    for i := 0; i < tape_slice_left_pad; i += 1 {
        fmt.print(" ", flush = false)
    }
    for i := 0; i < tape_slice_len; i += 1 {
        idx := (i + leftmost_idx) %% 65536;
        fmt.print("|", flush = false)

        value := tape[idx]
        switch value {
        case 0..<10: fmt.printf(" %i ", value, flush = false)
        case 10..<100: fmt.printf(" %i", value, flush = false)
        case 100..=255: fmt.printf("%i", value, flush = false)
        case: fmt.printf("N/A", flush = false)
        }
    }
    fmt.print("|", flush = false)
    for i := tape_slice_left_pad + tape_slice_width; i < cols; i += 1 {
        fmt.print(" ", flush = false)
    }
    // fmt.printf("cols: %i, tape_slice_len: %i, tape_slice_width: %i, pad: %i", cols, tape_slice_len, tape_slice_width, tape_slice_left_pad, flush = false)
    fmt.print(ansi.CSI + ansi.CNL, flush = false)

    ptr_offset := tape_slice_len % 2 == 0 ? cols / 2 - 2 : cols / 2 - 1
    for i := 0; i < ptr_offset; i += 1 {
        fmt.print(" ", flush = false)
    }
    fmt.print("^", flush = false)
    for i := ptr_offset + 1; i < cols; i += 1 {
        fmt.print(" ", flush = false)
    }

    fmt.print(ansi.CSI + ansi.CNL, TERM_RESET, sep = "", flush = false)
}

print_code :: proc(
    tkns: []Atom, src: string, 
    code_row_offset, code_col_offset: int, 
    code_width, code_height: int,
    curr_tkn_idx: int,
    looping_tkns: []int
) {
    next_closing_tkn : Maybe(int) = nil
    if len(looping_tkns) > 0 {
        loop_count := 0; 
        for 
            i := looping_tkns[len(looping_tkns) - 1] + 1;
            i < len(tkns); 
            i += 1
        {
            if tkns[i].tkn == Tkn.StartLoop {
                loop_count += 1
            } else if tkns[i].tkn == Tkn.EndLoop && loop_count > 0 {
                loop_count -= 1
            } else if tkns[i].tkn == Tkn.EndLoop {
                next_closing_tkn = i
                break
            }
        }
    }

    lines := strings.split_lines(src)
    defer delete(lines)
    lines_slice := lines[code_row_offset : min(len(lines), code_row_offset+code_height)]

    for line, n in lines_slice {
        fmt.printf(
            "%s%s% *i %s", 
            LINE_NUM_COLOR_BG, 
            LINE_NUM_COLOR_FG,
            LINE_NUM_WIDTH, 
            int(code_row_offset) + n,
            TERM_RESET,
            flush = false
        )

        fmt.print(CODE_COLOR_BG, flush = false)
        for char, i in line {
            if i >= code_width {
                break
            }
            print_tkn(
                tkns, char, 
                code_row_offset + int(n), code_col_offset + int(i), 
                curr_tkn_idx, looping_tkns, next_closing_tkn
            )
        }
        for j := len(line); j < int(code_width); j += 1 {
            fmt.print(" ", flush = false)
        }
        fmt.print(TERM_RESET, flush = false)

        fmt.printf(ansi.CSI + ansi.CNL, flush = false)
    }
    for i := len(lines_slice); i < code_height; i += 1 {
        fmt.print(
            LINE_NUM_COLOR_BG, 
            "    ", 
            TERM_RESET,
            sep = "",
            flush = false
        )

        fmt.print(CODE_COLOR_BG)
        for j := 0; j < code_width; j += 1 {
            fmt.print(" ", flush = false)
        }
        fmt.print(TERM_RESET, ansi.CSI + ansi.CNL, sep = "", flush = false)
    }
}

print_output :: proc(
    output: string, 
    output_width, output_height: int,
    out_row_offset, out_col_offset: int, 
    rows, cols: int
) {
    lines := strings.split_lines(output)
    defer delete(lines)
    lines_slice := lines[out_row_offset : min(len(lines), out_row_offset+output_height)]

    for line, n in lines_slice {
        fmt.printf(
            "%s%s% *i %s", 
            LINE_NUM_COLOR_BG, 
            LINE_NUM_COLOR_FG,
            LINE_NUM_WIDTH, 
            out_row_offset + n,
            TERM_RESET,
            flush = false
        )

        fmt.print(CODE_COLOR_BG, flush = false)
        for char, i in line[out_col_offset:] {
            if i >= output_width {
                break
            }
            fmt.print(char, flush = false)
        }
        for j := len(line); j < output_width; j += 1 {
            fmt.print(" ", flush = false)
        }
        fmt.print(TERM_RESET, flush = false)

        fmt.printf(ansi.CSI + ansi.CNL, flush = false)
    }

    for i := len(lines_slice); i < output_height; i += 1 {
        fmt.print(
            LINE_NUM_COLOR_BG, 
            "    ", 
            TERM_RESET,
            sep = "",
            flush = false
        )

        fmt.print(CODE_COLOR_BG)
        for j := 0; j < output_width; j += 1 {
            fmt.print(" ", flush = false)
        }
        fmt.print(TERM_RESET, ansi.CSI + ansi.CNL, sep = "", flush = false)
    }
}

print_tkn :: proc(
    tkns: []Atom, char: rune,
    row, col: int, 
    curr_tkn_idx: int,
    looping_tkns: []int,
    next_closing_tkn: Maybe(int),
) {
    is_curr_tkn := curr_tkn_idx < len(tkns) && 
        tkns[curr_tkn_idx].row == row + 1 && 
        tkns[curr_tkn_idx].col == col + 1

    if is_curr_tkn {
        fmt.print( 
            CURR_ATOM_BG, 
            CURR_ATOM_FG, 
            char, 
            TERM_RESET, 
            CODE_COLOR_BG,
            sep = "",
            flush = false
        )
        return
    }

    switch char {
    case '<', '>': 
        fmt.print(
            ARROW_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case '-', '+': 
        fmt.print(
            ARITHMETIC_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case ',', '.': 
        fmt.print(
            IO_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case '[':
        if len(looping_tkns) > 0 {
            if loop_tkn := tkns[looping_tkns[len(looping_tkns) - 1]]; 
                loop_tkn.row == row + 1 && 
                loop_tkn.col == col + 1 
            {
                fmt.print(
                    LOOPING_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
                    sep = "", flush = false
                )
                return
            } 
        }
        
        fmt.print(
            LOOP_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case ']': 
        idx, ok := next_closing_tkn.(int)
        if loop_tkn := tkns[idx]; ok &&
            loop_tkn.row == row + 1 && 
            loop_tkn.col == col + 1 
        {
            fmt.print(
                LOOPING_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
                sep = "", flush = false
            )
            return
        }

        fmt.print(
            LOOP_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case '#'     : 
        fmt.print(
            BREAK_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    case         : 
        fmt.print(
            COMMENT_COLOR, char, TERM_RESET, CODE_COLOR_BG, 
            sep = "", flush = false
        )
    }
}

print_msg :: proc(
    cols: int,
    msg: Msg,
) {
    msg_string := msg_to_string(msg)
    fmt.print(MSG_COLOR_BG)

    msg_lines := strings.split_lines(msg_string)
    defer delete(msg_lines)

    for msg_line in msg_lines {
        msg_line_suffix := strings.repeat(" ", cols - len(msg_line))
        defer delete(msg_line_suffix)

        msg_line_filled := strings.concatenate({
            msg_line,
            msg_line_suffix
        })
        defer delete(msg_line_filled)

        fmt.print(msg_line_filled, ansi.CSI + ansi.CNL, sep = "")
    }
    
    for i := len(msg_lines); i < MSG_HEIGHT; i += 1 {
        for j := 0; j < cols; j += 1 {
            fmt.print(" ", flush = false)
        }
        fmt.print(ansi.CSI + ansi.CNL, flush = false)
    }

    fmt.print(TERM_RESET)
}

print_cmd_buffer :: proc(cmd_buffer: string, cols: int) {
    buffer_width := cols - len(CMD_PREFIX)

    fmt.print(CMD_COLOR_BG, CMD_PREFIX, sep = "", flush = false)

    cmd_buffer_suffix := strings.repeat(" ", int(buffer_width) - len(cmd_buffer))
    defer delete(cmd_buffer_suffix)

    cmd_buffer_filled := strings.concatenate({cmd_buffer, cmd_buffer_suffix})
    defer delete(cmd_buffer_filled)

    fmt.print(cmd_buffer_filled, TERM_RESET, sep = "", flush = false)
}

print_repl_info :: proc(
    tkns: []Atom, 
    row_offset, col_offset: int, 
    cols: int, 
    curr_tkn_idx: int
) {
    curr_tkn_string := curr_tkn_string(tkns, curr_tkn_idx)
    offset_string   := offset_string(row_offset, col_offset)
    padding := strings.repeat(" ", cols - len(curr_tkn_string) - len(offset_string))
    defer delete(padding)
    fmt.print(
        INFO_COLOR_BG, 
        curr_tkn_string, padding, offset_string, 
        TERM_RESET, 
        sep = "", flush = false
    )
}

curr_tkn_string :: proc(tkns: []Atom, curr_tkn_idx: int) -> string {
    if curr_tkn_idx >= len(tkns) {
        return fmt.aprintf("Program Finished")
    }
    return fmt.aprintf(
        "Current Token: %s at (%i, %i)", 
        tkns[curr_tkn_idx].tkn, 
        tkns[curr_tkn_idx].col, 
        tkns[curr_tkn_idx].row
    )
}

offset_string :: proc(row_offset: int, col_offset: int) -> string {
    return fmt.aprintf(
        "(%i, %i)",
        col_offset,
        row_offset,
    )
}

fix_cursor :: proc(cmd_cursor: int) {
    builder_bytes : [4]byte 
    builder := strings.builder_from_bytes(builder_bytes[:])
    strings.write_int(&builder, cmd_cursor + len(CMD_PREFIX))
    offset := strings.to_string(builder)
    move_cursor := strings.concatenate({ansi.CSI, offset, ansi.CUF})
    defer delete(move_cursor)

    fmt.print(ansi.CSI + ansi.CPL, move_cursor, TERM_RESET, sep = "", flush = false)
}

INFO_HEIGHT :: TAPE_HEIGHT + 
    MSG_HEIGHT + 
    CMD_INPUT_HEIGHT + 
    INTERPRETER_ENV_DATA_HEIGHT
TAPE_HEIGHT                 :: 3
MSG_HEIGHT                  :: 5
CMD_INPUT_HEIGHT            :: 1
INTERPRETER_ENV_DATA_HEIGHT :: 1

BACKSPACE :: 0x08
DEL :: 0x7f
NEWLINE :: '\n'
RET :: '\r'

TOTAL_LINE_NUM_WIDTH :: LINE_NUM_WIDTH + LINE_NUM_PADDING
LINE_NUM_WIDTH   :: 3
LINE_NUM_PADDING :: 1

ENTER_ALTERNATE_SCREEN :: ansi.CSI + "?1049h" + ansi.SGR
LEAVE_ALTERNATE_SCREEN :: ansi.CSI + "?1049l" + ansi.SGR

ERASE_SCREEN :: ansi.CSI + "2J"

CMD_PREFIX :: "> "

TERM_RESET        :: ansi.CSI + ansi.RESET                         + ansi.SGR
CURR_ATOM_BG      :: ansi.CSI + ansi.BG_WHITE                      + ansi.SGR
CURR_ATOM_FG      :: ansi.CSI + ansi.FG_COLOR_24_BIT + ";33;33;33" + ansi.SGR
ARROW_COLOR       :: ansi.CSI + ansi.FG_BRIGHT_GREEN               + ansi.SGR
ARITHMETIC_COLOR  :: ansi.CSI + ansi.FG_BRIGHT_YELLOW              + ansi.SGR
IO_COLOR          :: ansi.CSI + ansi.FG_BRIGHT_BLUE                + ansi.SGR
LOOP_COLOR        :: ansi.CSI + ansi.FG_BRIGHT_MAGENTA             + ansi.SGR
LOOPING_COLOR     :: ansi.CSI + ansi.FG_BRIGHT_CYAN                + ansi.SGR
BREAK_COLOR       :: ansi.CSI + ansi.FG_WHITE                      + ansi.SGR
COMMENT_COLOR     :: ansi.CSI + ansi.FG_GREEN                      + ansi.SGR
LINE_NUM_COLOR_BG :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";33;33;33" + ansi.SGR
LINE_NUM_COLOR_FG :: ansi.CSI + ansi.FG_WHITE                      + ansi.SGR
TAPE_COLOR_BG     :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";44;44;77" + ansi.SGR
TAPE_COLOR_FG     :: ansi.CSI + ansi.FG_BRIGHT_BLACK               + ansi.SGR
CODE_COLOR_BG     :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";0;60;86"  + ansi.SGR
MSG_COLOR_BG      :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";44;44;77" + ansi.SGR
CMD_COLOR_BG      :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";11;11;33" + ansi.SGR
INFO_COLOR_BG     :: ansi.CSI + ansi.BG_COLOR_24_BIT + ";44;44;77" + ansi.SGR