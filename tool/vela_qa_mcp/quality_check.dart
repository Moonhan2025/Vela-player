import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/quality/enhancement_runtime_inspector.dart';

void main(){
  test('QA runtime validates separate physical dual, upscale and RIFE slots',() async {
    final runtime=await inspectEnhancementRuntime(Platform.environment['QA_QUALITY_ROOT']!);
    expect(runtime.verified,true);
    expect(runtime.ajiTrtDllPresent,true);
    final roles=<int,(bool,bool)>{
      for(final s in runtime.slots) s.slotIndex:(s.usesUpscale,s.usesRife)
    };
    expect(roles,{1:(true,true),2:(true,false),3:(false,true)});
    expect(runtime.slots.where((s)=>s.usesRife).every((s)=>s.rifeFactor==2.0),true);
  });
}
