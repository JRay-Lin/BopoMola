import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetDecoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

public final class JsignNameLauncher {
    private static final String ENV_NAME = "WIN_SIGN_PROGRAM_NAME_B64";
    private static final int MAX_B64_LEN = 512;
    private static final int MAX_NAME_LEN = 128;

    private JsignNameLauncher() {
    }

    private static void fail(String reason) {
        System.err.println("error: JsignNameLauncher: " + reason);
        System.exit(2);
    }

    public static void main(String[] args) throws Exception {
        String b64 = System.getenv(ENV_NAME);
        if (b64 == null || b64.isEmpty() || b64.length() > MAX_B64_LEN || (b64.length() % 4) != 0) {
            fail("missing or invalid base64 length in " + ENV_NAME);
        }
        for (int i = 0; i < b64.length(); i++) {
            char c = b64.charAt(i);
            boolean ok = (c >= 'A' && c <= 'Z')
                || (c >= 'a' && c <= 'z')
                || (c >= '0' && c <= '9')
                || c == '+'
                || c == '/'
                || c == '=';
            if (!ok) {
                fail("disallowed character in " + ENV_NAME);
            }
        }

        byte[] raw;
        try {
            raw = Base64.getDecoder().decode(b64);
        } catch (IllegalArgumentException ex) {
            fail("base64 decode failed for " + ENV_NAME);
            return;
        }
        if (raw.length == 0 || !Base64.getEncoder().encodeToString(raw).equals(b64)) {
            fail("non-canonical base64 encoding in " + ENV_NAME);
        }

        String decoded;
        try {
            CharsetDecoder decoder = StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT);
            decoded = decoder.decode(ByteBuffer.wrap(raw)).toString();
        } catch (CharacterCodingException ex) {
            fail("invalid UTF-8 bytes in " + ENV_NAME);
            return;
        }

        if (decoded.isEmpty() || decoded.isBlank() || decoded.length() > MAX_NAME_LEN || decoded.startsWith("-")) {
            fail("decoded program name failed length, blank, or prefix validation");
        }
        boolean allSpaces = true;
        for (int i = 0; i < decoded.length(); i++) {
            char ch = decoded.charAt(i);
            if (!Character.isWhitespace(ch) && !Character.isSpaceChar(ch)) {
                allSpaces = false;
            }
            if (ch < 0x20 || ch == 0x7F || (ch >= 0x80 && ch <= 0x9F)) {
                fail("decoded program name contains disallowed control character");
            }
            if (Character.isSurrogate(ch)) {
                fail("decoded program name contains disallowed surrogate character");
            }
            if (ch == 0x2028 || ch == 0x2029 || Character.getType(ch) == Character.FORMAT) {
                fail("decoded program name contains disallowed separator or format character");
            }
        }
        if (allSpaces) {
            fail("decoded program name is whitespace-only");
        }

        if (args == null || args.length == 0 || args[0] == null || !args[0].startsWith("-")) {
            fail("missing jsign options or disallowed subcommand");
        }
        for (String arg : args) {
            if (arg == null) {
                fail("null argument rejected");
            }
            if (arg.equals("-") || arg.equals("--") || arg.startsWith("-n") || arg.startsWith("--n")) {
                fail("disallowed option or terminator in forwarded arguments");
            }
        }

        String[] forwarded = new String[args.length + 2];
        forwarded[0] = "--name";
        forwarded[1] = decoded;
        System.arraycopy(args, 0, forwarded, 2, args.length);
        net.jsign.JsignCLI.main(forwarded);
    }
}
