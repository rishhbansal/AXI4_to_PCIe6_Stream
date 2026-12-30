# AXI4-Stream to PCIe Gen 6 Protocol Bridge (RTL to GDSII)
### SARCATHON 2026 — Updated RTL, Verification & SkyWater 130nm Implementation

[![Verilog](https://img.shields.io/badge/HDL-Verilog-blue.svg)](rtl/)
[![PDK](https://img.shields.io/badge/PDK-SkyWater%20130nm%20(sky130hd)-green.svg)](axi4_pcie6_bridge_top_sky130hd.gds)
[![Flow](https://img.shields.io/badge/Physical%20Design-OpenROAD%20%2F%20ORFS-purple.svg)](axi4_pcie6_bridge_top_sky130hd.gds)
[![FPGA Timing](https://img.shields.io/badge/Vivado%20200MHz-WNS%20%2B0.256ns%20(MET)-brightgreen.svg)](rtl/)
[![KLayout DRC](https://img.shields.io/badge/Sky130%20KLayout%20DRC-0%20Violations-success.svg)](axi4_pcie6_bridge_top_sky130hd.gds)

A synthesizable **dual-port 512-bit AXI4-Stream to 4-lane PAM4 PCIe Gen 6 (`256-Byte` / `2048-bit` FLIT) Protocol Bridge** implemented from Verilog RTL through FPGA timing closure (`200 MHz` in Vivado) and **SkyWater 130 nm (`sky130hd`) GDSII** (`0` KLayout DRC violations, `0` detailed-route DRCs).

---

## System Architecture

```text
        SmartNIC Network (512-bit)               ML Accelerator (512-bit)
       [s0_axis_tdata, tkeep, tvalid]         [s1_axis_tdata, tkeep, tvalid]
                     \                                      /
                      v                                    v
     +-------------------------------------------------------------------------+
     | LAYER 1: Interconnect Layer (pcie6_crossbar_top.v, s2_axis_regslice.v)  |
     | - Packet-locked Round-Robin Arbiter (atomic TLAST packet framing)       |
     | - 2-Slot Skid Buffer (breaks combinational ready/valid loops)           |
     +-------------------------------------------------------------------------+
                                          |
                                          v  Raw Internal Parallel Bus (512-bit)
     +-------------------------------------------------------------------------+
     | LAYER 2: Link Layer (pcie6_link_layer.v, s2_crc32_gen.v, pcie6_fec.v)   |
     | - Packs 1..4 beats into fixed 256-Byte (2048-bit) FLITs w/ TKEEP mask   |
     | - 2-Stage Balanced 64-bit TKEEP Popcount (LUT4 -> pop8 -> binary tree)  |
     | - Parameterized IEEE 802.3 CRC-32 (0xEDB88320), sequential 256-bit TX   |
     | - 2-Stage Pipelined 8-Slice [2048, 2036, 4] Extended Hamming SEC-DED    |
     +-------------------------------------------------------------------------+
                                          |
                                          v  System-Synchronous 256-bit Bus (8 beats/FLIT)
     +-------------------------------------------------------------------------+
     | LAYER 3: Protocol-to-PHY Layer (pcie6_protocol_to_phy.v)                |
     | - 4-Lane Round-Robin Byte Striping (8 bytes / 64 bits per lane/cycle)   |
     | - Gray-Coded PAM4 Mapping: 00->00, 01->01, 10->11, 11->10               |
     +-------------------------------------------------------------------------+
                                          |
                                          v  4-Lane Parallel Symbol Bus (32 symbols/lane/clk)
                                [To Multi-Lane SerDes PHY]
```

### Key RTL Improvements in This Revision
1. **Compact Parameterized CRC-32 ([`rtl/s2_crc32_gen.v`](rtl/s2_crc32_gen.v)):** Replaced 1,179 lines of unrolled equations with a 56-line parameterized `s2_crc32_beat #(parameter DATA_W)` module implementing reflected IEEE 802.3 (`0xEDB88320`) CRC-32.
2. **Pipelined TX Link Layer ([`rtl/pcie6_link_layer.v`](rtl/pcie6_link_layer.v) & [`rtl/pcie6_fec.v`](rtl/pcie6_fec.v)):**
   - Added `pcie6_fec_encoder_pipe`: splits the 2,036-bit full-FLIT SEC-DED Hamming parity tree into 8 slices (`7×256` + `1×244` bits) across 2 registered stages.
   - Replaced combinational 512-bit TX CRC behind `TKEEP` masking with a registered 256-bit sequential CRC (`u_crc256`) over prefetched half-beats.
   - Replaced the serial `TKEEP` popcount loop with a 2-stage balanced popcount (`pop4_fn` -> `pop8_reg` -> binary adder tree).
3. **Sequential RX CRC Reuse ([`rtl/pcie6_flit_depacketizer.v`](rtl/pcie6_flit_depacketizer.v)):** Replaced 4 chained combinational RX CRC blocks (`u_rx_crc0..3`) with a single reused `s2_crc32_beat #(.DATA_W(512))` operating beat-by-beat.
4. **Lint Cleanliness:** Added exhaustive `default:` branches in PAM4 Gray mappers (`pcie6_protocol_to_phy.v`, `pcie6_phy_to_protocol.v`), removed unused CRC dummy wires, and cleaned static bit-width warnings.

---

## FPGA Synthesis & Timing Closure (Vivado)

Targeting `axi4_pcie6_bridge_top` at **`200 MHz` (`5.0 ns`)** in Vivado (Out-of-Context mode for the 1,420-port internal IP bus):

| Timing Check | Slack | Failing Endpoints | Total Endpoints | Status |
| :--- | :--- | :--- | :--- | :--- |
| **Setup (`WNS`)** | **`+0.256 ns`** (`TNS = 0.000 ns`) | **`0`** | `9,520` | **MET** |
| **Hold (`WHS`)** | **`+0.122 ns`** (`THS = 0.000 ns`) | **`0`** | `9,520` | **MET** |
| **Pulse Width (`WPWS`)** | **`+2.000 ns`** (`TPWS = 0.000 ns`) | **`0`** | `4,830` | **MET** |

---

## ASIC Physical Implementation (SkyWater 130 nm — `sky130hd` / ORFS)

The updated top-level TX bridge (`axi4_pcie6_bridge_top`) was implemented end-to-end through **OpenROAD-flow-scripts (ORFS)** targeting **SkyWater 130 nm (`sky130hd`)**:

| Signoff Metric | Result |
| :--- | :--- |
| **Technology / Cell Library** | SkyWater 130 nm (`sky130_fd_sc_hd`, `met1`–`met5`) |
| **Final GDSII Layout** | [`axi4_pcie6_bridge_top_sky130hd.gds`](axi4_pcie6_bridge_top_sky130hd.gds) (`46 MB`) |
| **KLayout Signoff DRC (`6_drc.lyrdb`)** | **`0` violations** |
| **OpenROAD Detailed-Route DRC (`5_route_drc.rpt`)** | **`0` violations** |
| **Post-SPEF Hold Timing (`min`)** | **`+0.404 ns` (`MET`)** |
| **Post-SPEF Setup Timing (`max`, `10.0 ns` target)** | `WNS = -9.12 ns` (`Fmax ≈ 52 MHz`; Yosys maps the `for`-loop CRC serially on 130 nm) |
| **Post-SPEF Total Power** | **`56.4 mW`** (`70.0%` internal, `30.0%` switching) |

---

## Verification Testbenches

### Invigilator Verification Suite (`invigilator_tb/`)
Self-checking protocol, arbitration, fault-injection, and fuzz testbenches designed to stress the full TX -> PAM4 -> RX loopback:
- [`invigilator_tb/tb_invig_1_protocol_framing.v`](invigilator_tb/tb_invig_1_protocol_framing.v) — AXI4-Stream `TKEEP` sweep (`1B..64B`), unaligned lengths, FLIT sequence/framing checks.
- [`invigilator_tb/tb_invig_2_arbitration_backpressure_reset.v`](invigilator_tb/tb_invig_2_arbitration_backpressure_reset.v) — Dual-port round-robin fairness, mid-packet stalls, random `phy_ready` backpressure, and mid-flight reset recovery.
- [`invigilator_tb/tb_invig_3_pam4_fec_saturation.v`](invigilator_tb/tb_invig_3_pam4_fec_saturation.v) — Full-FLIT PAM4 single-bit error correction (`fec_corrected`), double-bit fatal detection/squelch (`fec_fatal`), and line-rate saturation.
- [`invigilator_tb/tb_invig_4_constrained_random_fuzz.v`](invigilator_tb/tb_invig_4_constrained_random_fuzz.v) — Constrained-random dual-port packet sizes, `TKEEP` patterns, and randomized backpressure.
- [`invigilator_tb/tb_invig_5_boundary_and_error_isolation.v`](invigilator_tb/tb_invig_5_boundary_and_error_isolation.v) — Boundary conditions, consecutive error isolation, and recovery verification.

### Original Regression Suite (`tb/` & `sim/`)
- [`tb/tb_crc_beat.v`](tb/tb_crc_beat.v), [`tb/tb_loopback.v`](tb/tb_loopback.v), [`tb/tb_workload_network.v`](tb/tb_workload_network.v), [`tb/tb_workload_ml.v`](tb/tb_workload_ml.v), [`tb/tb_fault_tolerance.v`](tb/tb_fault_tolerance.v), [`tb/tb_bridge_complete.v`](tb/tb_bridge_complete.v)

---

## Running Simulations in Vivado (Tcl Console)

```tcl
catch {close_sim -force}
set_property top tb_invig_1_protocol_framing [get_filesets sim_1]
update_compile_order -fileset sim_1
launch_simulation
run all
```

View the SkyWater 130 nm layout in KLayout:
```bash
klayout axi4_pcie6_bridge_top_sky130hd.gds
```

---

## Repository Structure

```text
AXI4_to_PCIe6_Stream/
├── rtl/                                # Synthesizable Verilog RTL (TX + Golden RX)
│   ├── axi4_pcie6_bridge_top.v         # Top-level TX bridge (GDSII top)
│   ├── pcie6_crossbar_top.v            # Dual 512-bit crossbar & packet-locked arbiter
│   ├── s2_axis_regslice.v              # 2-slot AXI4-Stream skid buffer
│   ├── pcie6_link_layer.v              # Pipelined 2048-bit FLIT packetizer
│   ├── s2_crc32_gen.v                  # Compact parameterized IEEE 802.3 CRC-32
│   ├── pcie6_fec.v                     # [2048, 2036, 4] SEC-DED FEC (comb + 2-stage pipe)
│   ├── pcie6_protocol_to_phy.v         # 4-lane striping & Gray-coded PAM4 mapper
│   ├── pcie6_phy_to_protocol.v         # Golden RX PAM4 demapper & destriper
│   └── pcie6_flit_depacketizer.v       # Golden RX FEC decoder, sequential CRC & AXI unpacker
├── invigilator_tb/                     # 5 adversarial invigilator testbenches
├── tb/                                 # Original unit & workload testbenches
├── sim/                                # Simulation artifacts
├── axi4_pcie6_bridge_top_sky130hd.gds  # Updated SkyWater 130 nm GDSII (0 KLayout DRC)
└── README.md
```

---

## License
Developed for the **SARCATHON 2026 Semicon Hackathon** (Student Alumni Relations Cell, IIT Bombay).  
Released under the Apache-2.0 License.
Built with the help of Antigravity (Google)
