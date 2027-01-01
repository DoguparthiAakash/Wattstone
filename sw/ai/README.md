# AI acceleration under Linux

`wsai` multiplies signed 8-bit matrices, the core of quantised neural
networks, on the Wattstone TPU. There is no kernel driver to build, so it
works on any RISC-V Linux booted on the machine; programs need root.

    # Python, on the machine
    import wsai
    with wsai.Device() as tpu:
        print(tpu.matmul([[1, 2]], [[3], [4]]))     # [[11]]

    # C
    cc -O2 your_program.c wsai.c

In the browser model the TPU finishes a job at once, so it is much faster
than the emulated processor. That says nothing about speed on a real chip.
No AI framework uses it yet; there is no vector extension (RVV) either.
