package main

import "core:fmt"
import "core:strings"

compile :: proc(tkns: []Atom) -> (output: string) {
    STACK_SIZE :: 65536
    
    output = strings.concatenate({
        output,
        "format ELF64 executable\n",
        "entry start\n\n",
        "segment readable executable\n\n",
        "start:\n",
        fmt.tprintf("    sub rsp, %i\n", STACK_SIZE),
        "    mov rax, 0\n",
        fmt.tprintf("    mov rcx, %i\n", STACK_SIZE / 8),
        "    mov rdi, rsp\n",
        "    rep stosq\n",
        "    mov rbx, 0\n\n"
    })

    loop_counter : u32 = 1
    start_loops : [dynamic]u32

    for atom in tkns {
        switch atom.tkn {
        case .Left: output = strings.concatenate({
            output,
            "    dec rbx\n",
            "    and rbx, 0xFFFF\n"
        })
	    case .Right: output = strings.concatenate({
            output,
            "    inc rbx\n",
            "    and rbx, 0xFFFF\n"
        })
	    case .Dec: output = strings.concatenate({
            output,
            "    dec byte [rsp + rbx]\n",
        })
	    case .Inc: output = strings.concatenate({
            output,
            "    inc byte [rsp + rbx]\n",
        })
	    case .StartLoop:
            append(&start_loops, loop_counter)
            output = strings.concatenate({
                output,
                fmt.tprintf("\n    START_LOOP_%i:\n", loop_counter),
                "    cmp byte [rsp + rbx], 0\n",
                fmt.tprintf("    je END_LOOP_%i\n", loop_counter),
            })
            loop_counter += 1
	    case .EndLoop:
            loop_idx := pop(&start_loops)
            output = strings.concatenate({
                output,
                fmt.tprintf("    jmp START_LOOP_%i\n", loop_idx),
                fmt.tprintf("    END_LOOP_%i:\n\n", loop_idx),
            })
	    case .Read: output = strings.concatenate({
            output,
            "    mov rax, 0\n",
            "    mov rdi, 0\n",
            "    lea rsi, [rsp + rbx]\n",
            "    mov rdx, 1\n",
            "    syscall\n",
        })
	    case .Write: output = strings.concatenate({
            output,
            "    mov rax, 1\n",
            "    mov rdi, 1\n",
            "    lea rsi, [rsp + rbx]\n",
            "    mov rdx, 1\n",
            "    syscall\n",
        })
	    case .Break: output = strings.concatenate({
            output,
            "\n    ; BREAKPOINT ; \n"
        })
        }
    }

    output = strings.concatenate({
        output,
        "    mov rax, 60\n",
        "    mov rdi, 0\n",
        "    syscall\n",
    })

    return
}