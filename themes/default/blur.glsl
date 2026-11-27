// Backdrop blur: one pass of a 9-tap Gaussian along params.xy (one texel step in uv; 0 = plain copy).
// Saber runs it 6 times per capture (copies down to quarter size, then 2 x horizontal + vertical).
// texture0 = the image being blurred. Must write opaque pixels.
void main() {
	vec2 dir = params.xy;
	vec3 c = texture(texture0, fragTexCoord).rgb * 0.2270270270;
	c += texture(texture0, fragTexCoord + dir * 1.3846153846).rgb * 0.3162162162;
	c += texture(texture0, fragTexCoord - dir * 1.3846153846).rgb * 0.3162162162;
	c += texture(texture0, fragTexCoord + dir * 3.2307692308).rgb * 0.0702702703;
	c += texture(texture0, fragTexCoord - dir * 3.2307692308).rgb * 0.0702702703;
	finalColor = vec4(c, 1.0);
}
