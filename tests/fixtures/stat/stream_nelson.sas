/* Analysis of means on SAS OnDemand 9.4 M9. Diffs compares each
   estimated mean to the precision-weighted average, identified by A. */
%put BVER=&sysvlong4;
%macro nel(id,k,ni,extra=);
data work.osnel&id;
  do i=1 to &k; do j=1 to &ni;
    y=i*i+mod(i*3+7*j,11); x=i*i+j; output;
  end; end;
run;
proc glimmix data=work.osnel&id;
  class i; model y=i &extra;
  lsmeans i / diff=anom adjust=nelson cl;
  ods output Diffs=work.osnd&id;
run;
data _null_; set work.osnd&id;
  put "NEL&id " i adjustment estimate best20. '|' stderr best20.
      '|' probt best20. '|' adjp best20. '|' adjlower best20. '|' adjupper best20.;
run;
%mend;
%nel(1,2,3+i); %nel(2,3,3+i); %nel(3,4,3+i);
%nel(4,4,5); %nel(5,5,3+i); %nel(6,4,3+i,extra=x);

/* Check the upper bound from five marginal tails. */
data _null_; set work.osnd5;
  b=probt*5;
  put 'OSQ20 ' i tvalue best20. '|' probt best20. '|' adjp best20. '|' b best20.;
run;
%macro nc(id,k,shift=,extra=,level=g);
data work.osnx&id;
  do g=1 to &k; do j=1 to 3+g;
    x=j+(&shift); y=g+mod(3*g+7*j,11); z=&k+1-g; output;
  end; end;
run;
proc glimmix data=work.osnx&id;
  class &level; model y=&level &extra;
  lsmeans &level / diff=anom adjust=nelson cl;
  ods output Diffs=work.osndx&id;
run;
data _null_; set work.osndx&id;
  crit=(estimate-adjlower)/stderr;
  put "OSQ&id " &level estimate best18. '|' stderr best18. '|' adjp best18. '|' crit best18.;
run;
%mend;
%nc(11,5,shift=0); %nc(12,6,shift=0); %nc(13,8,shift=0); %nc(14,12,shift=0);
%nc(15,4,shift=0,extra=x); %nc(16,4,shift=g,extra=x); %nc(17,4,shift=g*g,extra=x);
%nc(18,5,shift=0,extra=x); %nc(19,6,shift=g,extra=x);
%nc(31,4,shift=g*g,extra=x,level=z); %nc(32,4,shift=g,extra=x,level=z);
%nc(33,3,shift=g,extra=x,level=z); %nc(34,3,shift=0,extra=x,level=z);
