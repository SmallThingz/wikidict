#include <jni.h>
#include <stddef.h>
#include <stdint.h>

extern uint8_t *wd_render(const uint8_t *,size_t,size_t *);
extern void wd_free(uint8_t *,size_t);

static jbyteArray transform(
    JNIEnv *env, jbyteArray input, uint8_t *(*fn)(const uint8_t *,size_t,size_t *)) {
    jsize size = (*env)->GetArrayLength(env,input);
    jbyte *bytes = (*env)->GetByteArrayElements(env,input,NULL);
    if (!bytes) return NULL;
    size_t n = 0;
    uint8_t *data = fn((uint8_t *)bytes,size,&n);
    (*env)->ReleaseByteArrayElements(env,input,bytes,JNI_ABORT);
    if (!data) return NULL;
    jbyteArray result = (*env)->NewByteArray(env,(jsize)n);
    if (result) (*env)->SetByteArrayRegion(env,result,0,(jsize)n,(jbyte *)data);
    wd_free(data,n);
    return result;
}
extern uint8_t *wd_merge(const uint8_t *,size_t,size_t *);
JNIEXPORT jbyteArray JNICALL Java_app_smallthingz_dict_BlobDecoder_renderNative(JNIEnv *env,jclass type,jbyteArray input){
    return transform(env,input,wd_render);
}
JNIEXPORT jbyteArray JNICALL Java_app_smallthingz_dict_BlobDecoder_mergeNative(JNIEnv *env,jclass type,jbyteArray input){
    return transform(env,input,wd_merge);
}
extern _Bool wd_assemble(const char *folder);
JNIEXPORT jboolean JNICALL Java_app_smallthingz_dict_BlobDecoder_assembleNative(JNIEnv *env,jclass type,jstring folder){
    if (!folder) return JNI_FALSE;
    const char *path = (*env)->GetStringUTFChars(env,folder,NULL);
    if (!path) return JNI_FALSE;
    jboolean ok = wd_assemble(path);
    (*env)->ReleaseStringUTFChars(env,folder,path);
    return ok;
}
extern _Bool wd_reselect(const char *, const char *, uint32_t, uint32_t);
extern uint32_t wd_section_mask(const char *);
JNIEXPORT jboolean JNICALL Java_app_smallthingz_dict_BlobDecoder_reselect(JNIEnv *env,jclass type,jstring folder,jstring existing,jint oldMask,jint newMask){
    const char *dir = (*env)->GetStringUTFChars(env,folder,NULL);
    if (!dir) return JNI_FALSE;
    const char *path = (*env)->GetStringUTFChars(env,existing,NULL);
    jboolean ok = path && wd_reselect(dir,path,oldMask,newMask);
    if (path) (*env)->ReleaseStringUTFChars(env,existing,path);
    (*env)->ReleaseStringUTFChars(env,folder,dir);
    return ok;
}
JNIEXPORT jint JNICALL Java_app_smallthingz_dict_BlobDecoder_sectionMask(JNIEnv *env,jclass type,jstring existing){
    const char *path = (*env)->GetStringUTFChars(env,existing,NULL);
    if (!path) return -1;
    jint mask = wd_section_mask(path);
    (*env)->ReleaseStringUTFChars(env,existing,path);
    return mask;
}
