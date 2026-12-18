// A volleyball in a fragment shader: 18 panels, seams, studio light and motion blur along its path.
const VERTEX = 'attribute vec2 p;void main(){gl_Position=vec4(p,0.,1.);}';
const FRAGMENT = `
precision highp float;
uniform vec2 size; uniform vec3 now; uniform vec3 before; uniform mat3 spin;
// Each cube face carries three strips, turned a quarter from its neighbours.
vec4 panel(vec3 n){
  vec3 a=abs(n); vec2 f;
  if(a.x>a.y&&a.x>a.z) f=n.yz/a.x; else if(a.y>a.z) f=n.zx/a.y; else f=n.xy/a.z;
  f=atan(f)*1.2732395;
  float strip=(f.x+1.)*1.5;
  float edge=min(min(fract(strip),1.-fract(strip))/1.5, 1.-abs(f.y));
  float middle=step(1.,strip)*step(strip,2.);
  vec3 white=vec3(.95,.955,.965), navy=vec3(.045,.12,.36);
  return vec4(mix(white,navy,middle),edge);
}
vec4 shade(vec2 at,vec3 ball){
  vec2 d=(at-ball.xy)/ball.z; float r=dot(d,d);
  float soft=1.5/ball.z;
  float alpha=1.-smoothstep(1.-soft*2.,1.,r);
  if(alpha<=0.) return vec4(0.);
  vec3 n=vec3(d.x,-d.y,sqrt(max(0.,1.-r)));
  vec4 p=panel(spin*n);
  float seam=smoothstep(0.,.045,p.w);
  float puff=smoothstep(0.,.22,p.w);
  vec3 key=normalize(vec3(-.45,.75,.65));
  float light=max(0.,dot(n,key));
  float shine=pow(max(0.,dot(reflect(-key,n),vec3(0.,0.,1.))),28.)*.35*puff;
  float rim=pow(1.-n.z,3.);
  vec3 c=p.rgb*(.2+light*.92)*mix(.3,1.,seam)*mix(.86,1.,puff);
  c+=shine+rim*(vec3(1.,.45,.12)*max(0.,n.x)+vec3(.15,.4,1.)*max(0.,-n.x))*.9;
  return vec4(c,1.)*alpha;
}
void main(){
  vec2 at=vec2(gl_FragCoord.x,size.y-gl_FragCoord.y);
  vec4 sum=vec4(0.);
  for(int i=0;i<14;i++) sum+=shade(at,mix(now,before,float(i)/14.*.6));
  gl_FragColor=sum/14.;
}`;

export class Ball {
  constructor(canvas, w, h) {
    [canvas.width, canvas.height] = [w, h];
    const gl = (this.gl = canvas.getContext('webgl', { preserveDrawingBuffer: true }));
    const program = gl.createProgram();
    for (const [type, source] of [
      [gl.VERTEX_SHADER, VERTEX],
      [gl.FRAGMENT_SHADER, FRAGMENT],
    ]) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw gl.getShaderInfoLog(shader);
      gl.attachShader(program, shader);
    }
    gl.linkProgram(program);
    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(0);
    gl.vertexAttribPointer(0, 2, gl.FLOAT, false, 0, 0);
    gl.viewport(0, 0, w, h);
    this.at = (name) => gl.getUniformLocation(program, name);
    gl.uniform2f(this.at('size'), w, h);
  }

  /** Draw the ball at [x, y, radius], blurred back towards where it was a frame ago. */
  draw(now, before, angle) {
    const gl = this.gl;
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (!now) return;
    const [s, c] = [Math.sin(angle), Math.cos(angle)];
    const [a, b] = [Math.sin(0.6 + angle * 0.3), Math.cos(0.6 + angle * 0.3)];
    gl.uniform3fv(this.at('now'), now);
    gl.uniform3fv(this.at('before'), before);
    gl.uniformMatrix3fv(this.at('spin'), false, [c, s * a, -s * b, 0, b, a, s, -c * a, c * b]);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}
