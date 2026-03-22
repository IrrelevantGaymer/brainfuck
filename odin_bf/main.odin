package main

import "core:fmt"
import "core:os"
import "core:strings"
import vmem "core:mem/virtual"

main1 :: proc() {
    arena: vmem.Arena
	arena_err := vmem.arena_init_growing(&arena)
	ensure(arena_err == nil)
	arena_alloc := vmem.arena_allocator(&arena)

    if len(os.args) <= 1 {
        fmt.println("Expected path to .bf file")
        return
    }
    file_path := os.args[1]

    if !strings.ends_with(file_path, ".bf") {
        fmt.println("Expected a .bf file, but found", file_path)
        return
    }

    file_name := strings.trim_suffix(file_path, ".bf")

    src_data, err := os.read_entire_file(file_path, arena_alloc)
    if err != nil {
        fmt.println("Could not open file", file_path)
        return
    }

    src := string(src_data)

    tkns, err1 := tokenize(src)
    if err1 != nil {
        print_token_error(file_path, err1)
        return
    } 
    defer delete(tkns)


    curr_tkn := tkns[0]
    // fmt.print(curr_tkn)

    fmt.print(ENTER_ALTERNATE_SCREEN)
    defer fmt.print(ERASE_SCREEN, LEAVE_ALTERNATE_SCREEN, sep = "")

    repl_loop(src, tkns[:])
}

main :: proc() {
    

    arena: vmem.Arena
	arena_err := vmem.arena_init_growing(&arena)
	ensure(arena_err == nil)
	arena_alloc := vmem.arena_allocator(&arena)

    if len(os.args) <= 1 {
        fmt.println("Expected path to .bf file")
        return
    }
    file_path := os.args[1]

    if !strings.ends_with(file_path, ".bf") {
        fmt.println("Expected a .bf file, but found", file_path)
        return
    }

    file_name := strings.trim_suffix(file_path, ".bf")

    src, err := os.read_entire_file(file_path, arena_alloc)
    if err != nil {
        fmt.println("Could not open file", file_path)
        return
    }

    tkns, err1 := tokenize(string(src))
    if err1 != nil {
        print_token_error(file_path, err1)
        return
    } 
    defer delete(tkns)

    output := compile(tkns[:])
    defer delete(output)

    output_file_name := strings.concatenate({file_name, ".asm"});
    defer delete(output_file_name)

    output_file, err2 := os.create(output_file_name)
    if err2 != nil {
        fmt.println("Could not create output file", output_file_name)
        return
    }
    defer os.close(output_file)

    _, err3 := os.write_string(output_file, output) 
    if err3 != nil {
        fmt.println("Could not write to output file", output_file_name)
        return
    }

    
}