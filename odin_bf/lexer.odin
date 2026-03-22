package main

import "core:fmt"

Atom :: struct {
    tkn: Tkn,
    row, col: int,
}

Tkn :: enum {
    // `<`
    Left,
    // `>`
    Right,
    // `-`
    Dec,
    // `+`
    Inc,
    // `[`
    StartLoop,
    // `]`
    EndLoop,
    // `,`
    Read,
    // `.`
    Write,
    // `#`
    Break,
}

TokenizeError :: union {
    UnclosedStartLoop,
    UnopenedEndLoop,
}

UnclosedStartLoop :: struct {
    start_loop_row, start_loop_col: int,
}

UnopenedEndLoop :: struct {
    end_loop_row, end_loop_col: int,
}

tokenize :: proc(src: string) -> (tkns: [dynamic]Atom, err: TokenizeError) {
    row, col : int = 1, 1
    start_loops : [dynamic]struct {row: int, col: int}
    defer if err != nil {
        delete(start_loops)
    }

    for c in src {
        switch c {
        case '\n': 
            row += 1
            col = 0
        case '<': append(&tkns, Atom {Tkn.Left, row, col})
        case '>': append(&tkns, Atom {Tkn.Right, row, col})
        case '-': append(&tkns, Atom {Tkn.Dec, row, col})
        case '+': append(&tkns, Atom {Tkn.Inc, row, col})
        case '[': 
            append(&tkns, Atom {Tkn.StartLoop, row, col})
            append(&start_loops, struct {row: int, col: int} {row, col} )
        case ']': 
            append(&tkns, Atom {Tkn.EndLoop, row, col})
            if len(&start_loops) == 0 {
                return nil, UnopenedEndLoop { row, col }
            }
            pop(&start_loops)
        case ',': append(&tkns, Atom {Tkn.Read, row, col})
        case '.': append(&tkns, Atom {Tkn.Write, row, col})
        case '#': append(&tkns, Atom {Tkn.Break, row, col})
        }
        col += 1
    }

    if len(&start_loops) > 0 {
        start_loop := pop(&start_loops) 
        return nil, UnclosedStartLoop {start_loop.row, start_loop.col}
    }

    return tkns, nil
} 

print_token_error :: proc(file_path: string, err: TokenizeError) {
    switch err in err {
    case UnclosedStartLoop: 
        fmt.printfln(
            "%s:%i:%i: ERROR: " + 
            "opening delimeter `[` does not " + 
            "have matching closing delimeter `]`", 
            file_path, 
            err.start_loop_row, 
            err.start_loop_col
        )
    case UnopenedEndLoop:
        fmt.printfln(
            "%s:%i:%i: ERROR: " + 
            "closing delimeter `]` does not " + 
            "have matching open delimeter `[`", 
            file_path, 
            err.end_loop_row, 
            err.end_loop_col
        )
    }
}