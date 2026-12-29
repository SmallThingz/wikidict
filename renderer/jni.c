#include <jni.h>
#include <stddef.h>
#include <stdint.h>

extern uint8_t *wd_render(const uint8_t *,size_t,size_t *);
extern void wd_free(uint8_t *,size_t);

JNIEXPORT jbyteArray JNICALL Java_app_smallthingz_dict_BlobDecoder_renderNative(
    JNIEnv *env, jclass type, jbyteArray input) {
    jsize size = (*env)->GetArrayLength(env,input);
    jbyte *bytes = (*env)->GetByteArrayElements(env,input,NULL);
    if (!bytes) return NULL;
    size_t n = 0;
    uint8_t *data = wd_render((uint8_t *)bytes,size,&n);
    (*env)->ReleaseByteArrayElements(env,input,bytes,JNI_ABORT);
    if (!data) return NULL;
    jbyteArray result = (*env)->NewByteArray(env,(jsize)n);
    if (result) (*env)->SetByteArrayRegion(env,result,0,(jsize)n,(jbyte *)data);
    wd_free(data,n);
    return result;
}

