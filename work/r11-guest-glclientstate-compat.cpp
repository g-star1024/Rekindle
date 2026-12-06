// Android 11 guest EGL candidate compatibility shim.
// The retained libOpenglCodecCommon.so has the GLClientState layout and
// bindTexture implementation but omits this setter from its dynamic export
// set. Keep the formal GLSharedGroup texture table wired without replacing the
// rest of the encoder library.
#include "GLClientState.h"

void GLClientState::setTextureData(SharedTextureDataMap* sharedTexData) {
    m_tex.textureRecs = sharedTexData;
}
