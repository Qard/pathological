require "./dotted_path"
require "./filter_expression"
require "./path_segment"

module Pathological
  # Streaming, zero-token-allocation recursive-descent parser for filter expressions.
  # Scans raw UTF-8 bytes directly without building intermediate token arrays or regexes.
  class FilterParser
    def self.parse(expression : String) : FilterExpression
      Scanner.new(expression, 0, expression.bytesize).parse
    end

    # Zero-copy slice entry point used by `PathParser` to avoid allocating a substring.
    def self.parse_slice(source : String, start : Int32, length : Int32) : FilterExpression
      Scanner.new(source, start, start + length).parse
    end

    def initialize(@expression : String)
    end

    def parse : FilterExpression
      Scanner.new(@expression, 0, @expression.bytesize).parse
    end

    private enum TokenKind : UInt8
      Eof
      LParen
      RParen
      At
      Dot
      LBracket
      RBracket
      Comma
      Star
      Colon
      And
      Or
      Not
      Eq
      Neq
      Lt
      Lte
      Gt
      Gte
      StringLit
      IntLit
      FloatLit
      Ident
      Param
    end

    private struct Token
      getter kind : TokenKind
      getter start : Int32
      getter length : Int32

      def initialize(@kind : TokenKind, @start : Int32 = 0, @length : Int32 = 0)
      end
    end

    # Stack-allocated streaming lexer + recursive-descent parser over a byte slice.
    private struct Scanner
      @source : String
      @ptr : Pointer(UInt8)
      @pos : Int32
      @end_pos : Int32
      @current : Token
      @has_peek : Bool
      @peek_tok : Token

      def initialize(@source : String, start : Int32, @end_pos : Int32)
        @ptr = @source.to_unsafe
        @pos = start
        @has_peek = false
        @peek_tok = Token.new(TokenKind::Eof)
        @current = Token.new(TokenKind::Eof)
        @current = next_token
      end

      def parse : FilterExpression
        expr = parse_or_expression
        unless @current.kind.eof?
          raise "Unexpected trailing token '#{slice_of(@current)}'"
        end
        expr
      end

      private def advance : Token
        tok = @current
        if @has_peek
          @current = @peek_tok
          @has_peek = false
        else
          @current = next_token
        end
        tok
      end

      private def peek_kind : TokenKind
        unless @has_peek
          @peek_tok = next_token
          @has_peek = true
        end
        @peek_tok.kind
      end

      private def expect(kind : TokenKind, label : String) : Token
        tok = advance
        unless tok.kind == kind
          raise "Expected '#{label}', got '#{tok.kind.eof? ? "end of expression" : slice_of(tok)}'"
        end
        tok
      end

      @[AlwaysInline]
      private def slice_of(tok : Token) : String
        @source.byte_slice(tok.start, tok.length)
      end

      @[AlwaysInline]
      private def token_equals?(tok : Token, lit : String) : Bool
        return false unless tok.length == lit.bytesize
        Slice.new(@ptr + tok.start, tok.length) == lit.to_slice
      end

      private def next_token : Token
        while @pos < @end_pos && whitespace?(@ptr[@pos])
          @pos &+= 1
        end
        return Token.new(TokenKind::Eof, @pos, 0) if @pos >= @end_pos

        start = @pos
        b = @ptr[start]
        case b
        when '('.ord
          @pos &+= 1
          Token.new(TokenKind::LParen, start, 1)
        when ')'.ord
          @pos &+= 1
          Token.new(TokenKind::RParen, start, 1)
        when '@'.ord
          @pos &+= 1
          Token.new(TokenKind::At, start, 1)
        when '.'.ord
          @pos &+= 1
          Token.new(TokenKind::Dot, start, 1)
        when '['.ord
          @pos &+= 1
          Token.new(TokenKind::LBracket, start, 1)
        when ']'.ord
          @pos &+= 1
          Token.new(TokenKind::RBracket, start, 1)
        when ','.ord
          @pos &+= 1
          Token.new(TokenKind::Comma, start, 1)
        when '*'.ord
          @pos &+= 1
          Token.new(TokenKind::Star, start, 1)
        when ':'.ord
          @pos &+= 1
          Token.new(TokenKind::Colon, start, 1)
        when '"'.ord
          scan_string_literal
        when '$'.ord
          scan_param
        when '&'.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '&'.ord
            @pos &+= 2
            Token.new(TokenKind::And, start, 2)
          else
            raise "Invalid character '&' at position #{@pos}"
          end
        when '|'.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '|'.ord
            @pos &+= 2
            Token.new(TokenKind::Or, start, 2)
          else
            raise "Invalid character '|' at position #{@pos}"
          end
        when '!'.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '='.ord
            @pos &+= 2
            Token.new(TokenKind::Neq, start, 2)
          else
            @pos &+= 1
            Token.new(TokenKind::Not, start, 1)
          end
        when '='.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '='.ord
            @pos &+= 2
            Token.new(TokenKind::Eq, start, 2)
          else
            raise "Invalid character '=' at position #{@pos}"
          end
        when '<'.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '='.ord
            @pos &+= 2
            Token.new(TokenKind::Lte, start, 2)
          else
            @pos &+= 1
            Token.new(TokenKind::Lt, start, 1)
          end
        when '>'.ord
          if @pos + 1 < @end_pos && @ptr[@pos + 1] == '='.ord
            @pos &+= 2
            Token.new(TokenKind::Gte, start, 2)
          else
            @pos &+= 1
            Token.new(TokenKind::Gt, start, 1)
          end
        else
          if digit?(b) || b == '-'.ord
            scan_number
          elsif ident_start?(b)
            scan_ident
          else
            raise "Unexpected character '#{b.unsafe_chr}' at position #{@pos}"
          end
        end
      end

      private def scan_string_literal : Token
        @pos &+= 1 # skip opening '"'
        start = @pos
        while @pos < @end_pos && @ptr[@pos] != '"'.ord
          if @ptr[@pos] == '\\'.ord
            @pos &+= 1
          end
          @pos &+= 1
        end
        raise "Unterminated string literal" if @pos >= @end_pos
        len = @pos - start
        @pos &+= 1 # skip closing '"'
        Token.new(TokenKind::StringLit, start, len)
      end

      private def scan_number : Token
        start = @pos
        @pos &+= 1 if @ptr[@pos] == '-'.ord
        is_float = false
        while @pos < @end_pos
          b = @ptr[@pos]
          if digit?(b)
            @pos &+= 1
          elsif b == '.'.ord && !is_float && @pos + 1 < @end_pos && digit?(@ptr[@pos + 1])
            is_float = true
            @pos &+= 1
          else
            break
          end
        end
        Token.new(is_float ? TokenKind::FloatLit : TokenKind::IntLit, start, @pos - start)
      end

      private def scan_ident : Token
        start = @pos
        while @pos < @end_pos && ident_part?(@ptr[@pos])
          @pos &+= 1
        end
        Token.new(TokenKind::Ident, start, @pos - start)
      end

      private def scan_param : Token
        @pos &+= 1 # skip '$'
        start = @pos
        raise "Expected parameter slot index after '$'" if @pos >= @end_pos || !digit?(@ptr[@pos])
        while @pos < @end_pos && digit?(@ptr[@pos])
          @pos &+= 1
        end
        Token.new(TokenKind::Param, start, @pos - start)
      end

      # Grammar: or_expr := and_expr ('||' and_expr)*
      private def parse_or_expression : FilterExpression
        expr = parse_and_expression
        while @current.kind.or?
          advance
          right = parse_and_expression
          expr = LogicalExpression.new("||", expr, right)
        end
        expr
      end

      # Grammar: and_expr := not_expr ('&&' not_expr)*
      private def parse_and_expression : FilterExpression
        expr = parse_not_expression
        while @current.kind.and?
          advance
          right = parse_not_expression
          expr = LogicalExpression.new("&&", expr, right)
        end
        expr
      end

      # Grammar: not_expr := '!' not_expr | comparison_expr
      private def parse_not_expression : FilterExpression
        if @current.kind.not?
          advance
          LogicalExpression.new("!", parse_not_expression)
        else
          parse_comparison_expression
        end
      end

      # Grammar: comparison_expr := primary ('==' | '!=' | '<' | '>' | '<=' | '>=') primary
      private def parse_comparison_expression : FilterExpression
        left = parse_primary_expression
        op = case @current.kind
             when .eq?  then "=="
             when .neq? then "!="
             when .lt?  then "<"
             when .lte? then "<="
             when .gt?  then ">"
             when .gte? then ">="
             else            return left
             end
        advance
        right = parse_primary_expression
        ComparisonExpression.new(left, op, right)
      end

      # Grammar: primary := '(' or_expr ')' | function_call | path_expr | literal
      private def parse_primary_expression : FilterExpression
        case @current.kind
        when .l_paren?
          advance
          expr = parse_or_expression
          expect(TokenKind::RParen, ")")
          expr
        when .at?
          parse_path_expression
        when .ident?
          if peek_kind.l_paren?
            parse_function_expression
          else
            parse_literal_expression
          end
        else
          parse_literal_expression
        end
      end

      # Parses `@.path.to.value[0]` directly into `PathExpression` without
      # re-joining strings or re-invoking `PathParser`. Uses zero-array fast path
      # for single-key paths (`@.age`, `@.name`, `@.user-id`).
      private def parse_path_expression : FilterExpression
        expect(TokenKind::At, "@")
        table = KEY_BYTE_TABLE.to_unsafe
        first_key : String? = nil
        segments : Array(PathSegment)? = nil

        loop do
          case @current.kind
          when .dot?
            # `@has_peek` is always false here, so `@pos` is right after `.`.
            if @pos < @end_pos && @ptr[@pos] == '.'.ord
              @pos &+= 1
              seg = if @pos < @end_pos && table[@ptr[@pos]] == 1_u8
                      key_start = @pos
                      @pos &+= 1
                      while @pos < @end_pos && table[@ptr[@pos]] == 1_u8
                        @pos &+= 1
                      end
                      RecursiveSegment.for(Pathological.ascii_slice(@ptr + key_start, @pos - key_start))
                    else
                      RecursiveSegment.for(nil)
                    end
              segs = ensure_path_segments(segments, first_key)
              first_key = nil
              segments = segs
              segs << seg
              @current = next_token
            else
              while @pos < @end_pos && whitespace?(@ptr[@pos])
                @pos &+= 1
              end
              if @pos < @end_pos && table[@ptr[@pos]] == 1_u8
                key_start = @pos
                @pos &+= 1
                while @pos < @end_pos && table[@ptr[@pos]] == 1_u8
                  @pos &+= 1
                end
                key = Pathological.ascii_slice(@ptr + key_start, @pos - key_start)
                if segments.nil? && first_key.nil?
                  first_key = key
                else
                  segs = ensure_path_segments(segments, first_key)
                  first_key = nil
                  segments = segs
                  segs << KeySegment.new(key)
                end
                @current = next_token
              elsif @pos < @end_pos && @ptr[@pos] == '$'.ord
                @pos &+= 1
                raise "Expected parameter slot index after '$'" if @pos >= @end_pos || !digit?(@ptr[@pos])
                s_start = @pos
                while @pos < @end_pos && digit?(@ptr[@pos])
                  @pos &+= 1
                end
                slot = parse_int32(Token.new(TokenKind::Param, s_start, @pos - s_start))
                segs = ensure_path_segments(segments, first_key)
                first_key = nil
                segments = segs
                segs << ParamKeySegment.new(slot)
                @current = next_token
              elsif @pos < @end_pos && @ptr[@pos] == '['.ord
                @current = next_token
                segs = ensure_path_segments(segments, first_key)
                first_key = nil
                segments = segs
                segs << parse_bracket_in_path
              else
                @current = next_token
                break
              end
            end
          when .l_bracket?
            segs = ensure_path_segments(segments, first_key)
            first_key = nil
            segments = segs
            segs << parse_bracket_in_path
          when .ident?
            key = slice_of(advance)
            if segments.nil? && first_key.nil?
              first_key = key
            else
              segs = ensure_path_segments(segments, first_key)
              first_key = nil
              segments = segs
              segs << KeySegment.new(key)
            end
          else
            break
          end
        end

        if key = first_key
          PathExpression.new(key)
        else
          PathExpression.new(segments || Array(PathSegment).new)
        end
      end

      @[AlwaysInline]
      private def ensure_path_segments(segments : Array(PathSegment)?, first_key : String?) : Array(PathSegment)
        return segments if segments
        segs = Array(PathSegment).new(2)
        segs << KeySegment.new(first_key) if first_key
        segs
      end

      private def parse_bracket_in_path : PathSegment
        expect(TokenKind::LBracket, "[")
        if @current.kind.star?
          advance
          expect(TokenKind::RBracket, "]")
          WildcardSegment.instance
        elsif @current.kind.colon?
          advance
          end_idx = @current.kind.int_lit? ? parse_int32(advance) : nil
          expect(TokenKind::RBracket, "]")
          SliceSegment.for(nil, end_idx)
        elsif @current.kind.param?
          slot = parse_int32(advance)
          expect(TokenKind::RBracket, "]")
          ParamIndexSegment.new(slot)
        elsif @current.kind.int_lit?
          first = parse_int32(advance)
          if @current.kind.colon?
            advance
            end_idx = @current.kind.int_lit? ? parse_int32(advance) : nil
            expect(TokenKind::RBracket, "]")
            SliceSegment.for(first, end_idx)
          else
            expect(TokenKind::RBracket, "]")
            IndexSegment.for(first)
          end
        else
          raise "Unexpected token in filter path bracket: '#{slice_of(@current)}'"
        end
      end

      # Parse function calls like exists(@.path)
      private def parse_function_expression : FilterExpression
        name = slice_of(advance)
        expect(TokenKind::LParen, "(")

        arguments = Array(FilterExpression).new(1)
        unless @current.kind.r_paren?
          arguments << parse_or_expression
          while @current.kind.comma?
            advance
            arguments << parse_or_expression
          end
        end

        expect(TokenKind::RParen, ")")
        FunctionExpression.new(name, arguments)
      end

      # Parse literals: strings, numbers, booleans, null
      private def parse_literal_expression : FilterExpression
        tok = advance
        case tok.kind
        when .eof?
          LiteralExpression.null
        when .string_lit?
          LiteralExpression.new(unescape_string(tok))
        when .int_lit?
          LiteralExpression.for(parse_int32(tok))
        when .float_lit?
          LiteralExpression.new(slice_of(tok).to_f64)
        when .param?
          ParamExpression.new(parse_int32(tok))
        when .ident?
          if token_equals?(tok, "true")
            LiteralExpression.for(true)
          elsif token_equals?(tok, "false")
            LiteralExpression.for(false)
          elsif token_equals?(tok, "null")
            LiteralExpression.null
          else
            raise "Unexpected token '#{slice_of(tok)}'"
          end
        else
          raise "Unexpected token '#{slice_of(tok)}'"
        end
      end

      # Fast string extraction: zero-overhead byte_slice unless an escape `\` is present.
      private def unescape_string(tok : Token) : String
        start = tok.start
        stop = start + tok.length
        i = start
        has_escape = false
        while i < stop
          if @ptr[i] == '\\'.ord
            has_escape = true
            break
          end
          i &+= 1
        end
        return @source.byte_slice(start, tok.length) unless has_escape

        String.build(tok.length) do |io|
          j = start
          while j < stop
            b = @ptr[j]
            if b == '\\'.ord && j + 1 < stop
              j &+= 1
              case @ptr[j]
              when 'n'.ord  then io << '\n'
              when 't'.ord  then io << '\t'
              when 'r'.ord  then io << '\r'
              when '"'.ord  then io << '"'
              when '\\'.ord then io << '\\'
              else               io.write_byte(@ptr[j])
              end
            else
              io.write_byte(b)
            end
            j &+= 1
          end
        end
      end

      # Zero-allocation ASCII Int32 parser directly over byte span.
      private def parse_int32(tok : Token) : Int32
        i = tok.start
        stop = tok.start + tok.length
        neg = false
        if i < stop && @ptr[i] == '-'.ord
          neg = true
          i &+= 1
        end
        raise "Invalid integer literal" if i >= stop
        val = 0_i64
        while i < stop
          val = val * 10 + (@ptr[i] - '0'.ord)
          i &+= 1
        end
        neg ? (-val).to_i32 : val.to_i32
      end

      @[AlwaysInline]
      private def whitespace?(b : UInt8) : Bool
        b == ' '.ord || b == '\t'.ord || b == '\n'.ord || b == '\r'.ord
      end

      @[AlwaysInline]
      private def digit?(b : UInt8) : Bool
        b >= '0'.ord && b <= '9'.ord
      end

      @[AlwaysInline]
      private def ident_start?(b : UInt8) : Bool
        (b >= 'a'.ord && b <= 'z'.ord) || (b >= 'A'.ord && b <= 'Z'.ord) || b == '_'.ord
      end

      @[AlwaysInline]
      private def ident_part?(b : UInt8) : Bool
        (b >= 'a'.ord && b <= 'z'.ord) || (b >= 'A'.ord && b <= 'Z'.ord) || (b >= '0'.ord && b <= '9'.ord) || b == '_'.ord || b == '-'.ord
      end
    end
  end
end
