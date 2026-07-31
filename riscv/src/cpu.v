// RISCV32I CPU top module
// port modification allowed for debugging purposes

module cpu(
  input  wire                 clk_in,			// system clock signal
  input  wire                 rst_in,			// reset signal
	input  wire					        rdy_in,			// ready signal, pause cpu when low

  input  wire [ 7:0]          mem_din,		// data input bus
  output reg  [ 7:0]          mem_dout,		// data output bus
  output reg  [31:0]          mem_a,			// address bus (only 17:0 is used)
  output reg                  mem_wr,			// write/read signal (1 for write)

	input  wire                 io_buffer_full, // 1 if uart buffer is full

	output wire [31:0]			dbgreg_dout		// cpu register output (debugging demo)
);

// Specifications:
// - Pause cpu(freeze pc, registers, etc.) when rdy_in is low
// - Memory read result will be returned in the next cycle. Write takes 1 cycle(no need to wait)
// - Memory is of size 128KB, with valid address ranging from 0x0 to 0x20000
// - I/O port is mapped to address higher than 0x30000 (mem_a[17:16]==2'b11)
// - 0x30000 read: read a byte from input
// - 0x30000 write: write a byte to output (write 0x00 is ignored)
// - 0x30004 read: read clocks passed since cpu starts (in dword, 4 bytes)
// - 0x30004 write: indicates program stop (will output '\0' through uart tx)

// Opcode definitions
localparam OP_LUI    = 7'b0110111;
localparam OP_AUIPC  = 7'b0010111;
localparam OP_JAL    = 7'b1101111;
localparam OP_JALR   = 7'b1100111;
localparam OP_BRANCH = 7'b1100011;
localparam OP_LOAD   = 7'b0000011;
localparam OP_STORE  = 7'b0100011;
localparam OP_IMM    = 7'b0010011;
localparam OP_REG    = 7'b0110011;

// CPU State Machine - simpler approach
localparam ST_IF    = 5'd0;   // Instruction fetch
localparam ST_ID    = 5'd5;   // Instruction decode
localparam ST_EX    = 5'd6;   // Execute
localparam ST_MEM   = 5'd7;   // Memory access
localparam ST_WB    = 5'd8;   // Write back

// Registers
reg [31:0] registers [0:31];
reg [31:0] pc;
reg [4:0]  state;
reg [2:0]  fetch_cycle; // 0-4 for fetching 4 bytes
reg [31:0] inst;
reg [31:0] inst_buffer;

// Decoded instruction
reg [6:0]  opcode;
reg [4:0]  rd, rs1, rs2;
reg [2:0]  funct3;
reg [6:0]  funct7;
reg [31:0] imm;
reg [31:0] rs1_val, rs2_val;
reg [31:0] alu_result;

// Memory access
reg [31:0] mem_addr;
reg [31:0] mem_buffer;
reg [2:0]  mem_cycle;
reg        mem_read;
reg        mem_write;

integer i;

assign dbgreg_dout = registers[10]; // a0 for debugging

always @(posedge clk_in) begin
  if (rst_in) begin
    pc <= 32'h00000000;
    state <= ST_IF;
    fetch_cycle <= 3'd0;
    mem_wr <= 1'b0;
    mem_a <= 32'h00000000;
    mem_dout <= 8'h00;

    for (i = 0; i < 32; i = i + 1) begin
      registers[i] <= 32'h00000000;
    end
  end
  else if (!rdy_in) begin
    // Pause - do nothing
  end
  else begin
    case (state)
      ST_IF: begin
        // Instruction fetch - request then wait for data
        case (fetch_cycle)
          3'd0: begin
            mem_a <= pc;
            mem_wr <= 1'b0;
            fetch_cycle <= 3'd1;
          end
          3'd1: begin
            inst_buffer[7:0] <= mem_din;
            mem_a <= pc + 1;
            fetch_cycle <= 3'd2;
          end
          3'd2: begin
            inst_buffer[15:8] <= mem_din;
            mem_a <= pc + 2;
            fetch_cycle <= 3'd3;
          end
          3'd3: begin
            inst_buffer[23:16] <= mem_din;
            mem_a <= pc + 3;
            fetch_cycle <= 3'd4;
          end
          3'd4: begin
            inst <= {mem_din, inst_buffer[23:0]};
            fetch_cycle <= 3'd0;
            state <= ST_ID;
          end
        endcase
      end

      ST_ID: begin
        // Decode
        opcode <= inst[6:0];
        rd <= inst[11:7];
        rs1 <= inst[19:15];
        rs2 <= inst[24:20];
        funct3 <= inst[14:12];
        funct7 <= inst[31:25];

        rs1_val <= (inst[19:15] == 5'b00000) ? 32'h00000000 : registers[inst[19:15]];
        rs2_val <= (inst[24:20] == 5'b00000) ? 32'h00000000 : registers[inst[24:20]];

        // Decode immediate
        case (inst[6:0])
          OP_LUI, OP_AUIPC:
            imm <= {inst[31:12], 12'b0};
          OP_JAL:
            imm <= {{11{inst[31]}}, inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};
          OP_JALR, OP_LOAD, OP_IMM:
            imm <= {{20{inst[31]}}, inst[31:20]};
          OP_BRANCH:
            imm <= {{19{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
          OP_STORE:
            imm <= {{20{inst[31]}}, inst[31:25], inst[11:7]};
          default:
            imm <= 32'h00000000;
        endcase

        state <= ST_EX;
      end

      ST_EX: begin
        mem_read <= 1'b0;
        mem_write <= 1'b0;

        case (opcode)
          OP_LUI: begin
            alu_result <= imm;
            pc <= pc + 4;
            state <= ST_WB;
          end

          OP_AUIPC: begin
            alu_result <= pc + imm;
            pc <= pc + 4;
            state <= ST_WB;
          end

          OP_JAL: begin
            alu_result <= pc + 4;
            pc <= pc + imm;
            state <= ST_WB;
          end

          OP_JALR: begin
            alu_result <= pc + 4;
            pc <= (rs1_val + imm) & ~32'h1;
            state <= ST_WB;
          end

          OP_BRANCH: begin
            case (funct3)
              3'b000: pc <= (rs1_val == rs2_val) ? pc + imm : pc + 4;
              3'b001: pc <= (rs1_val != rs2_val) ? pc + imm : pc + 4;
              3'b100: pc <= ($signed(rs1_val) < $signed(rs2_val)) ? pc + imm : pc + 4;
              3'b101: pc <= ($signed(rs1_val) >= $signed(rs2_val)) ? pc + imm : pc + 4;
              3'b110: pc <= (rs1_val < rs2_val) ? pc + imm : pc + 4;
              3'b111: pc <= (rs1_val >= rs2_val) ? pc + imm : pc + 4;
              default: pc <= pc + 4;
            endcase
            state <= ST_IF;
          end

          OP_LOAD: begin
            mem_addr <= rs1_val + imm;
            mem_read <= 1'b1;
            mem_cycle <= 3'd0;
            state <= ST_MEM;
          end

          OP_STORE: begin
            mem_addr <= rs1_val + imm;
            mem_write <= 1'b1;
            mem_cycle <= 3'd0;
            state <= ST_MEM;
          end

          OP_IMM: begin
            case (funct3)
              3'b000: alu_result <= rs1_val + imm;
              3'b010: alu_result <= ($signed(rs1_val) < $signed(imm)) ? 32'h1 : 32'h0;
              3'b011: alu_result <= (rs1_val < imm) ? 32'h1 : 32'h0;
              3'b100: alu_result <= rs1_val ^ imm;
              3'b110: alu_result <= rs1_val | imm;
              3'b111: alu_result <= rs1_val & imm;
              3'b001: alu_result <= rs1_val << imm[4:0];
              3'b101: alu_result <= inst[30] ? ($signed(rs1_val) >>> imm[4:0]) : (rs1_val >> imm[4:0]);
            endcase
            pc <= pc + 4;
            state <= ST_WB;
          end

          OP_REG: begin
            case (funct3)
              3'b000: alu_result <= funct7[5] ? (rs1_val - rs2_val) : (rs1_val + rs2_val);
              3'b001: alu_result <= rs1_val << rs2_val[4:0];
              3'b010: alu_result <= ($signed(rs1_val) < $signed(rs2_val)) ? 32'h1 : 32'h0;
              3'b011: alu_result <= (rs1_val < rs2_val) ? 32'h1 : 32'h0;
              3'b100: alu_result <= rs1_val ^ rs2_val;
              3'b101: alu_result <= funct7[5] ? ($signed(rs1_val) >>> rs2_val[4:0]) : (rs1_val >> rs2_val[4:0]);
              3'b110: alu_result <= rs1_val | rs2_val;
              3'b111: alu_result <= rs1_val & rs2_val;
            endcase
            pc <= pc + 4;
            state <= ST_WB;
          end

          default: begin
            pc <= pc + 4;
            state <= ST_IF;
          end
        endcase
      end

      ST_MEM: begin
        if (mem_read) begin
          // Memory load
          case (funct3)
            3'b000, 3'b100: begin // LB, LBU
              case (mem_cycle)
                3'd0: begin
                  mem_a <= mem_addr;
                  mem_wr <= 1'b0;
                  mem_cycle <= 3'd1;
                end
                3'd1: begin
                  alu_result <= (funct3[2]) ? {24'b0, mem_din} : {{24{mem_din[7]}}, mem_din};
                  pc <= pc + 4;
                  state <= ST_WB;
                end
              endcase
            end

            3'b001, 3'b101: begin // LH, LHU
              case (mem_cycle)
                3'd0: begin
                  mem_a <= mem_addr;
                  mem_wr <= 1'b0;
                  mem_cycle <= 3'd1;
                end
                3'd1: begin
                  mem_buffer[7:0] <= mem_din;
                  mem_a <= mem_addr + 1;
                  mem_cycle <= 3'd2;
                end
                3'd2: begin
                  alu_result <= (funct3[2]) ? {16'b0, mem_din, mem_buffer[7:0]} : {{16{mem_din[7]}}, mem_din, mem_buffer[7:0]};
                  pc <= pc + 4;
                  state <= ST_WB;
                end
              endcase
            end

            3'b010: begin // LW
              case (mem_cycle)
                3'd0: begin
                  mem_a <= mem_addr;
                  mem_wr <= 1'b0;
                  mem_cycle <= 3'd1;
                end
                3'd1: begin
                  mem_buffer[7:0] <= mem_din;
                  mem_a <= mem_addr + 1;
                  mem_cycle <= 3'd2;
                end
                3'd2: begin
                  mem_buffer[15:8] <= mem_din;
                  mem_a <= mem_addr + 2;
                  mem_cycle <= 3'd3;
                end
                3'd3: begin
                  mem_buffer[23:16] <= mem_din;
                  mem_a <= mem_addr + 3;
                  mem_cycle <= 3'd4;
                end
                3'd4: begin
                  alu_result <= {mem_din, mem_buffer[23:0]};
                  pc <= pc + 4;
                  state <= ST_WB;
                end
              endcase
            end

            default: begin
              pc <= pc + 4;
              state <= ST_IF;
            end
          endcase
        end
        else if (mem_write) begin
          // Memory store
          case (funct3)
            3'b000: begin // SB
              mem_a <= mem_addr;
              mem_dout <= rs2_val[7:0];
              mem_wr <= 1'b1;
              pc <= pc + 4;
              mem_wr <= 1'b0;
              state <= ST_IF;
            end

            3'b001: begin // SH
              case (mem_cycle)
                3'd0: begin
                  mem_a <= mem_addr;
                  mem_dout <= rs2_val[7:0];
                  mem_wr <= 1'b1;
                  mem_cycle <= 3'd1;
                end
                3'd1: begin
                  mem_a <= mem_addr + 1;
                  mem_dout <= rs2_val[15:8];
                  mem_wr <= 1'b1;
                  pc <= pc + 4;
                  mem_wr <= 1'b0;
                  state <= ST_IF;
                end
              endcase
            end

            3'b010: begin // SW
              case (mem_cycle)
                3'd0: begin
                  mem_a <= mem_addr;
                  mem_dout <= rs2_val[7:0];
                  mem_wr <= 1'b1;
                  mem_cycle <= 3'd1;
                end
                3'd1: begin
                  mem_a <= mem_addr + 1;
                  mem_dout <= rs2_val[15:8];
                  mem_wr <= 1'b1;
                  mem_cycle <= 3'd2;
                end
                3'd2: begin
                  mem_a <= mem_addr + 2;
                  mem_dout <= rs2_val[23:16];
                  mem_wr <= 1'b1;
                  mem_cycle <= 3'd3;
                end
                3'd3: begin
                  mem_a <= mem_addr + 3;
                  mem_dout <= rs2_val[31:24];
                  mem_wr <= 1'b1;
                  pc <= pc + 4;
                  mem_wr <= 1'b0;
                  state <= ST_IF;
                end
              endcase
            end

            default: begin
              pc <= pc + 4;
              mem_wr <= 1'b0;
              state <= ST_IF;
            end
          endcase
        end
        else begin
          state <= ST_WB;
        end
      end

      ST_WB: begin
        if (rd != 5'b00000 && opcode != OP_BRANCH && opcode != OP_STORE) begin
          registers[rd] <= alu_result;
        end
        state <= ST_IF;
      end

      default: state <= ST_IF;
    endcase
  end
end

endmodule
