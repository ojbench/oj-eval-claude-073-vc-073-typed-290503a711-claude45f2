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

// CPU State Machine
localparam STATE_IF        = 4'd0;
localparam STATE_IF_1      = 4'd1;
localparam STATE_IF_2      = 4'd2;
localparam STATE_IF_3      = 4'd3;
localparam STATE_IF_4      = 4'd4;
localparam STATE_ID        = 4'd5;
localparam STATE_EX        = 4'd6;
localparam STATE_MEM       = 4'd7;
localparam STATE_MEM_WAIT  = 4'd8;
localparam STATE_WB        = 4'd9;

// Registers
reg [31:0] registers [0:31];
reg [31:0] pc;
reg [3:0]  state;
reg [31:0] inst;
reg [31:0] inst_buffer;
reg [31:0] mem_buffer;
reg [1:0]  mem_byte_idx;
reg [1:0]  mem_access_size; // 0=byte, 1=half, 2=word

// Decoded instruction
reg [6:0]  opcode;
reg [4:0]  rd, rs1, rs2;
reg [2:0]  funct3;
reg [6:0]  funct7;
reg [31:0] imm;
reg [31:0] rs1_val, rs2_val;
reg [31:0] alu_result;
reg [31:0] mem_addr;
reg        is_mem_read;
reg        is_mem_write;

integer i;

assign dbgreg_dout = registers[10]; // a0 for debugging

// Sign extension functions
function [31:0] sign_extend_i;
  input [31:0] inst_in;
  begin
    sign_extend_i = {{20{inst_in[31]}}, inst_in[31:20]};
  end
endfunction

function [31:0] sign_extend_s;
  input [31:0] inst_in;
  begin
    sign_extend_s = {{20{inst_in[31]}}, inst_in[31:25], inst_in[11:7]};
  end
endfunction

function [31:0] sign_extend_b;
  input [31:0] inst_in;
  begin
    sign_extend_b = {{19{inst_in[31]}}, inst_in[31], inst_in[7], inst_in[30:25], inst_in[11:8], 1'b0};
  end
endfunction

function [31:0] sign_extend_u;
  input [31:0] inst_in;
  begin
    sign_extend_u = {inst_in[31:12], 12'b0};
  end
endfunction

function [31:0] sign_extend_j;
  input [31:0] inst_in;
  begin
    sign_extend_j = {{11{inst_in[31]}}, inst_in[31], inst_in[19:12], inst_in[20], inst_in[30:21], 1'b0};
  end
endfunction

always @(posedge clk_in) begin
  if (rst_in) begin
    pc <= 32'h00000000;
    state <= STATE_IF;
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
      STATE_IF: begin
        // Start instruction fetch - byte 0
        mem_a <= pc;
        mem_wr <= 1'b0;
        state <= STATE_IF_1;
      end

      STATE_IF_1: begin
        // Fetch byte 0, request byte 1
        inst_buffer[7:0] <= mem_din;
        mem_a <= pc + 1;
        state <= STATE_IF_2;
      end

      STATE_IF_2: begin
        // Fetch byte 1, request byte 2
        inst_buffer[15:8] <= mem_din;
        mem_a <= pc + 2;
        state <= STATE_IF_3;
      end

      STATE_IF_3: begin
        // Fetch byte 2, request byte 3
        inst_buffer[23:16] <= mem_din;
        mem_a <= pc + 3;
        state <= STATE_IF_4;
      end

      STATE_IF_4: begin
        // Fetch byte 3, complete instruction
        inst <= {mem_din, inst_buffer[23:0]};
        state <= STATE_ID;
      end

      STATE_ID: begin
        // Decode instruction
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
          OP_LUI, OP_AUIPC: imm <= sign_extend_u(inst);
          OP_JAL: imm <= sign_extend_j(inst);
          OP_JALR, OP_LOAD, OP_IMM: imm <= sign_extend_i(inst);
          OP_BRANCH: imm <= sign_extend_b(inst);
          OP_STORE: imm <= sign_extend_s(inst);
          default: imm <= 32'h00000000;
        endcase

        state <= STATE_EX;
      end

      STATE_EX: begin
        // Execute
        is_mem_read <= 1'b0;
        is_mem_write <= 1'b0;

        case (opcode)
          OP_LUI: begin
            alu_result <= imm;
            pc <= pc + 4;
            state <= STATE_WB;
          end

          OP_AUIPC: begin
            alu_result <= pc + imm;
            pc <= pc + 4;
            state <= STATE_WB;
          end

          OP_JAL: begin
            alu_result <= pc + 4;
            pc <= pc + imm;
            state <= STATE_WB;
          end

          OP_JALR: begin
            alu_result <= pc + 4;
            pc <= (rs1_val + imm) & ~32'h1;
            state <= STATE_WB;
          end

          OP_BRANCH: begin
            case (funct3)
              3'b000: if (rs1_val == rs2_val) pc <= pc + imm; else pc <= pc + 4; // BEQ
              3'b001: if (rs1_val != rs2_val) pc <= pc + imm; else pc <= pc + 4; // BNE
              3'b100: if ($signed(rs1_val) < $signed(rs2_val)) pc <= pc + imm; else pc <= pc + 4; // BLT
              3'b101: if ($signed(rs1_val) >= $signed(rs2_val)) pc <= pc + imm; else pc <= pc + 4; // BGE
              3'b110: if (rs1_val < rs2_val) pc <= pc + imm; else pc <= pc + 4; // BLTU
              3'b111: if (rs1_val >= rs2_val) pc <= pc + imm; else pc <= pc + 4; // BGEU
              default: pc <= pc + 4;
            endcase
            state <= STATE_IF;
          end

          OP_LOAD: begin
            mem_addr <= rs1_val + imm;
            is_mem_read <= 1'b1;
            case (funct3[1:0])
              2'b00: mem_access_size <= 2'd0; // LB/LBU - 1 byte
              2'b01: mem_access_size <= 2'd1; // LH/LHU - 2 bytes
              2'b10: mem_access_size <= 2'd2; // LW - 4 bytes
              default: mem_access_size <= 2'd0;
            endcase
            state <= STATE_MEM;
          end

          OP_STORE: begin
            mem_addr <= rs1_val + imm;
            is_mem_write <= 1'b1;
            case (funct3[1:0])
              2'b00: mem_access_size <= 2'd0; // SB - 1 byte
              2'b01: mem_access_size <= 2'd1; // SH - 2 bytes
              2'b10: mem_access_size <= 2'd2; // SW - 4 bytes
              default: mem_access_size <= 2'd0;
            endcase
            state <= STATE_MEM;
          end

          OP_IMM: begin
            case (funct3)
              3'b000: alu_result <= rs1_val + imm; // ADDI
              3'b010: alu_result <= ($signed(rs1_val) < $signed(imm)) ? 32'h1 : 32'h0; // SLTI
              3'b011: alu_result <= (rs1_val < imm) ? 32'h1 : 32'h0; // SLTIU
              3'b100: alu_result <= rs1_val ^ imm; // XORI
              3'b110: alu_result <= rs1_val | imm; // ORI
              3'b111: alu_result <= rs1_val & imm; // ANDI
              3'b001: alu_result <= rs1_val << imm[4:0]; // SLLI
              3'b101: begin
                if (inst[30]) // SRAI
                  alu_result <= $signed(rs1_val) >>> imm[4:0];
                else // SRLI
                  alu_result <= rs1_val >> imm[4:0];
              end
            endcase
            pc <= pc + 4;
            state <= STATE_WB;
          end

          OP_REG: begin
            case (funct3)
              3'b000: begin
                if (funct7[5]) // SUB
                  alu_result <= rs1_val - rs2_val;
                else // ADD
                  alu_result <= rs1_val + rs2_val;
              end
              3'b001: alu_result <= rs1_val << rs2_val[4:0]; // SLL
              3'b010: alu_result <= ($signed(rs1_val) < $signed(rs2_val)) ? 32'h1 : 32'h0; // SLT
              3'b011: alu_result <= (rs1_val < rs2_val) ? 32'h1 : 32'h0; // SLTU
              3'b100: alu_result <= rs1_val ^ rs2_val; // XOR
              3'b101: begin
                if (funct7[5]) // SRA
                  alu_result <= $signed(rs1_val) >>> rs2_val[4:0];
                else // SRL
                  alu_result <= rs1_val >> rs2_val[4:0];
              end
              3'b110: alu_result <= rs1_val | rs2_val; // OR
              3'b111: alu_result <= rs1_val & rs2_val; // AND
            endcase
            pc <= pc + 4;
            state <= STATE_WB;
          end

          default: begin
            pc <= pc + 4;
            state <= STATE_IF;
          end
        endcase
      end

      STATE_MEM: begin
        if (is_mem_read) begin
          // Start memory read
          mem_a <= mem_addr;
          mem_wr <= 1'b0;
          mem_byte_idx <= 2'd0;
          state <= STATE_MEM_WAIT;
        end
        else if (is_mem_write) begin
          // Start memory write
          mem_a <= mem_addr;
          mem_dout <= rs2_val[7:0];
          mem_wr <= 1'b1;
          mem_byte_idx <= 2'd0;
          state <= STATE_MEM_WAIT;
        end
        else begin
          state <= STATE_WB;
        end
      end

      STATE_MEM_WAIT: begin
        if (is_mem_read) begin
          // Handle memory read
          case (mem_byte_idx)
            2'd0: begin
              mem_buffer[7:0] <= mem_din;
              if (mem_access_size == 2'd0) begin
                // 1 byte read complete
                if (funct3[2]) // LBU
                  alu_result <= {24'b0, mem_din};
                else // LB
                  alu_result <= {{24{mem_din[7]}}, mem_din};
                pc <= pc + 4;
                state <= STATE_WB;
              end
              else begin
                mem_a <= mem_addr + 1;
                mem_byte_idx <= 2'd1;
              end
            end
            2'd1: begin
              mem_buffer[15:8] <= mem_din;
              if (mem_access_size == 2'd1) begin
                // 2 byte read complete
                if (funct3[2]) // LHU
                  alu_result <= {16'b0, mem_din, mem_buffer[7:0]};
                else // LH
                  alu_result <= {{16{mem_din[7]}}, mem_din, mem_buffer[7:0]};
                pc <= pc + 4;
                state <= STATE_WB;
              end
              else begin
                mem_a <= mem_addr + 2;
                mem_byte_idx <= 2'd2;
              end
            end
            2'd2: begin
              mem_buffer[23:16] <= mem_din;
              mem_a <= mem_addr + 3;
              mem_byte_idx <= 2'd3;
            end
            2'd3: begin
              // 4 byte read complete
              alu_result <= {mem_din, mem_buffer[23:0]};
              pc <= pc + 4;
              state <= STATE_WB;
            end
          endcase
        end
        else if (is_mem_write) begin
          // Handle memory write
          case (mem_byte_idx)
            2'd0: begin
              if (mem_access_size == 2'd0) begin
                // 1 byte write complete
                mem_wr <= 1'b0;
                pc <= pc + 4;
                state <= STATE_IF;
              end
              else begin
                mem_a <= mem_addr + 1;
                mem_dout <= rs2_val[15:8];
                mem_byte_idx <= 2'd1;
              end
            end
            2'd1: begin
              if (mem_access_size == 2'd1) begin
                // 2 byte write complete
                mem_wr <= 1'b0;
                pc <= pc + 4;
                state <= STATE_IF;
              end
              else begin
                mem_a <= mem_addr + 2;
                mem_dout <= rs2_val[23:16];
                mem_byte_idx <= 2'd2;
              end
            end
            2'd2: begin
              mem_a <= mem_addr + 3;
              mem_dout <= rs2_val[31:24];
              mem_byte_idx <= 2'd3;
            end
            2'd3: begin
              // 4 byte write complete
              mem_wr <= 1'b0;
              pc <= pc + 4;
              state <= STATE_IF;
            end
          endcase
        end
      end

      STATE_WB: begin
        // Write back
        if (rd != 5'b00000 && opcode != OP_BRANCH && opcode != OP_STORE) begin
          registers[rd] <= alu_result;
        end
        state <= STATE_IF;
      end

      default: begin
        state <= STATE_IF;
      end
    endcase
  end
end

endmodule
