# consumer r8/proguard rules that AGP packs as 'proguard.txt' into mcumgr-laerdal-wrapper.aar   dotnet-android picks them up from the .aar when
# the consuming app enables r8 (AndroidLinkTool=r8) so that apps dont need to carry their own keep-rules for this library   see GH #155
#
# the rules for the nordic libs and jackson are shipped separately (see 'exportBindingDependencies' in build.gradle and the <ProguardConfiguration>
# items in Laerdal.McuMgr.Bindings.Android.NetX.targets)

# the c# bindings reach every class and member of the wrapper by name via jni (and the c# subclasses override its callbacks) so r8 must neither
# strip nor rename any of them   r8 cannot see these usages because they live on the managed side
-keep class no.laerdal.mcumgr_laerdal_wrapper.** { *; }

# jackson needs the generic signatures and the annotations of the nordic response classes at runtime   the nordic rules ask for 'Annotation'
# which doesnt match the actual attribute names (RuntimeVisibleAnnotations etc) so we ask for them properly here
-keepattributes Signature,InnerClasses,EnclosingMethod,*Annotation*
